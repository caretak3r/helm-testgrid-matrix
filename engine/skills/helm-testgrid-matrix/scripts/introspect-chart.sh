#!/usr/bin/env bash
# Build a JSON profile of a Helm chart for feasibility analysis.
#
# Usage: introspect-chart.sh <chart_dir> [--values-map]
# Output: phase 5 profile JSON, or a draft v1 YAML map with --values-map.
#
# This is a HEURISTIC scan — it answers questions like "is this pod template's
# volumes block driven by .Values?" via grep, not full Go-template evaluation.
# Good enough for feasibility verdicts; never substitutes for a real helm install.
set -euo pipefail

CHART_DIR="${1:?usage: introspect-chart.sh <chart_dir> [--values-map]}"
if [ "${2:-}" = --values-map ] && [ "$#" -eq 2 ]; then
  [ -f "$CHART_DIR/Chart.yaml" ] || { echo "ERROR: no Chart.yaml in $CHART_DIR" >&2; exit 1; }
  grid="$(cd "$(dirname "${BASH_SOURCE[0]}")/../engine/testgrid" && pwd)"
  # Keep the draft read-only, including in a vendored skill with no virtualenv.
  exec uv run --quiet --project "$grid" --frozen --isolated --no-dev \
    python -I -m helm_testgrid_matrix.commands.values_map "$CHART_DIR"
fi
[ "$#" -eq 1 ] || { echo "usage: introspect-chart.sh <chart_dir> [--values-map]" >&2; exit 2; }
[ -d "$CHART_DIR/templates" ] || { echo "ERROR: no templates/ in $CHART_DIR" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "ERROR: jq required" >&2; exit 1; }

# Parse Chart.yaml name/version
if command -v yq >/dev/null 2>&1; then
  name=$(yq    '.name'    "$CHART_DIR/Chart.yaml")
  version=$(yq '.version' "$CHART_DIR/Chart.yaml")
else
  name=$({ grep -E '^name:'    "$CHART_DIR/Chart.yaml" || true; } | head -1 | awk '{print $2}' | tr -d '"')
  version=$({ grep -E '^version:' "$CHART_DIR/Chart.yaml" || true; } | head -1 | awk '{print $2}' | tr -d '"')
fi

# Top-level value keys (best-effort)
values_keys_json="[]"
if [ -f "$CHART_DIR/values.yaml" ]; then
  if command -v yq >/dev/null 2>&1; then
    values_keys_json=$(yq -o=json '. | keys' "$CHART_DIR/values.yaml" 2>/dev/null || echo "[]")
  fi
fi

# TLS-ish references anywhere under templates/ or values.yaml
tls_refs=false
if grep -RIE -l 'tls|cert-manager|cacert|Certificate' "$CHART_DIR" >/dev/null 2>&1; then
  tls_refs=true
fi

# Already has helm tests?
already_has_tests=false
if [ -d "$CHART_DIR/templates/tests" ] && [ -n "$(ls -A "$CHART_DIR/templates/tests" 2>/dev/null)" ]; then
  already_has_tests=true
fi

# Every literal top-level kind in template source. Source, not `helm template`:
# most charts ship Ingress/HTTPRoute disabled, so the default render hides them.
# shortcut: own templates only, subcharts under charts/ are not scanned; add them when a chart's testable surface lives in a subchart.
kinds_json=$({ grep -rhE '^kind:[[:space:]]*["'\'']?[A-Za-z]' "$CHART_DIR/templates" || true; } \
  | awk '{print $2}' | tr -d "\"'\r" | sort -u | jq -R . | jq -s .)

# A StatefulSet's volumeClaimTemplates creates PVCs with no PVC kind in source
claim_templates=false
if grep -rqE '^[[:space:]]*volumeClaimTemplates:' "$CHART_DIR/templates"; then
  claim_templates=true
fi

# A Service whose type is LoadBalancer or set from values
lb_service=false
while IFS= read -r f; do
  if grep -qE '^[[:space:]]*type:[[:space:]]*(LoadBalancer|\{\{)' "$f"; then
    lb_service=true
    break
  fi
done < <(grep -rlE '^kind:[[:space:]]*["'\'']?Service["'\'']?[[:space:]]*$' "$CHART_DIR/templates" || true)

# Label and annotation contracts that no kind shows. Non-comment lines of
# templates (helpers too) or values.yaml, where charts often keep the key.
chart_refs() {
  grep -rqsE "^[^#]*($1)" "$CHART_DIR/templates" "$CHART_DIR/values.yaml"
}
grafana_dashboard=false
if chart_refs 'grafana_dashboard([^_[:alnum:]]|$)'; then
  grafana_dashboard=true
fi
external_dns=false
if chart_refs 'external-dns\.alpha\.kubernetes\.io/'; then
  external_dns=true
fi

# A Secret read without the chart rendering one: secretKeyRef, secretRef
# (envFrom) or a `secret:` volume source. Templates only, since a values.yaml
# key named secret is not a reference.
secret_refs=false
if grep -rqsE '^[^#]*(secretKeyRef|secretRef|[[:space:]-]secret:)' "$CHART_DIR/templates"; then
  secret_refs=true
fi

# A securityContext that sets something. `{}` and an empty block do not count.
# A value-driven one (`{{ ... }}` on the key line or the line after it) counts
# only when values.yaml gives some *SecurityContext key a non-empty map.
# shortcut: any non-empty *SecurityContext map in values.yaml counts, even one
# nested under a toggle left off, and without yq a value-driven one is missed.
security_context=false
sc_kinds=$({ find "$CHART_DIR/templates" -type f -exec awk '
  FNR == 1 { pend = 0 }
  /^[[:space:]]*#/ { next }
  pend { if ($0 ~ /^[[:space:]]*$/) next; print ($0 ~ /\{\{/ ? "driven" : "literal"); pend = 0 }
  /securityContext:/ {
    v = $0; sub(/^.*securityContext:[[:space:]]*/, "", v)
    if (v == "") pend = 1
    else if (v ~ /^\{\{/) print "driven"
    else if (v !~ /^\{[[:space:]]*\}[[:space:]]*(#.*)?$/ && v !~ /^#/) print "literal"
  }' {} + || true; } | sort -u)
case "$sc_kinds" in
  *literal*) security_context=true ;;
  *driven*)
    if [ -f "$CHART_DIR/values.yaml" ] && command -v yq >/dev/null 2>&1 \
      && [ "$(yq '[.. | select(tag == "!!map") | to_entries[] | select(.key | test("(?i)securitycontext$")) | select((.value | tag == "!!map") and ((.value | length) > 0))] | length > 0' "$CHART_DIR/values.yaml" 2>/dev/null)" = true ]; then
      security_context=true
    fi ;;
esac

# Per-template analysis
pod_kinds=()
templates_buf="["
first=1
while IFS= read -r f; do
  [ -f "$f" ] || continue
  rel="${f#"$CHART_DIR"/}"

  # Extract the first `kind:` value (skip Helm conditionals)
  kind=$({ grep -E '^kind:' "$f" || true; } | head -1 | awk '{print $2}' | tr -d '"')
  case "$kind" in
    Deployment|StatefulSet|DaemonSet|Job|CronJob|ReplicaSet) ;;
    *) continue ;;
  esac
  pod_kinds+=("$kind")

  has_volumes=$(grep -qE '^\s*volumes:'      "$f" && echo true || echo false)
  has_mounts=$(grep  -qE '^\s*volumeMounts:' "$f" && echo true || echo false)
  vols_value_driven=$(awk '/^[[:space:]]*volumes:/,/^[^[:space:]]/' "$f" | grep -q '{{' && echo true || echo false)
  mounts_value_driven=$(awk '/^[[:space:]]*volumeMounts:/,/^[^[:space:]]/' "$f" | grep -q '{{' && echo true || echo false)
  pod_ann_value_driven=$(grep -qE 'podAnnotations|template:.*\{\{|annotations:.*\{\{' "$f" && echo true || echo false)
  pod_lbl_value_driven=$(grep -qE 'podLabels|labels:[^}]*\{\{' "$f" && echo true || echo false)
  env_value_driven=$(awk '/^[[:space:]]*env:/,/^[[:space:]]*[a-zA-Z]/' "$f" | grep -q '{{' && echo true || echo false)
  host_network=$(grep -qE '^\s*hostNetwork:\s*true' "$f" && echo true || echo false)

  entry=$(jq -n \
    --arg path "$rel" \
    --arg kind "$kind" \
    --argjson hv "$has_volumes" \
    --argjson vd "$vols_value_driven" \
    --argjson hm "$has_mounts" \
    --argjson md "$mounts_value_driven" \
    --argjson av "$pod_ann_value_driven" \
    --argjson lv "$pod_lbl_value_driven" \
    --argjson ev "$env_value_driven" \
    --argjson hn "$host_network" \
    '{
      path: $path,
      kind: $kind,
      has_volumes_block:           $hv,
      volumes_value_driven:        $vd,
      has_volume_mounts:           $hm,
      volume_mounts_value_driven:  $md,
      pod_annotations_value_driven: $av,
      pod_labels_value_driven:     $lv,
      env_value_driven:            $ev,
      host_network:                $hn
    }')
  if [ $first -eq 1 ]; then
    templates_buf="${templates_buf}${entry}"
    first=0
  else
    templates_buf="${templates_buf},${entry}"
  fi
done < <(find "$CHART_DIR/templates" -type f \( -name "*.yaml" -o -name "*.yml" \) | sort)
templates_buf="${templates_buf}]"

# Dedup pod_kinds
pod_kinds_json="[]"
if [ ${#pod_kinds[@]} -gt 0 ]; then
  pod_kinds_json=$(printf '%s\n' "${pod_kinds[@]}" | sort -u | jq -R . | jq -s .)
fi

# Signals: what this chart has that an integration could break. Each one keys
# a primer list in references/signals.yaml (joined by scan-chart.sh).
signals_json=$(jq -n \
  --argjson k "$kinds_json" \
  --argjson pk "$pod_kinds_json" \
  --argjson tls "$tls_refs" \
  --argjson ct "$claim_templates" \
  --argjson lb "$lb_service" \
  --argjson gd "$grafana_dashboard" \
  --argjson ed "$external_dns" \
  --argjson sr "$secret_refs" \
  --argjson sc "$security_context" \
  '[
    ("ingress"            | select($k | index("Ingress"))),
    ("gateway-api"        | select($k | any(test("^(Gateway|(HTTP|GRPC|TLS|TCP|UDP)Route)$")))),
    ("network-policy"     | select($k | index("NetworkPolicy"))),
    ("persistent-storage" | select($ct or ($k | index("PersistentVolumeClaim")))),
    ("load-balancer"      | select($lb)),
    ("workload"           | select($pk | length > 0)),
    ("tls"                | select($tls)),
    ("prometheus-operator" | select($k | any(test("^(ServiceMonitor|PodMonitor|PrometheusRule|Probe|ScrapeConfig)$")))),
    ("alerting"           | select($k | any(test("^(PrometheusRule|AlertmanagerConfig)$")))),
    ("opentelemetry"      | select($k | any(test("^(OpenTelemetryCollector|Instrumentation)$")))),
    ("grafana-dashboard"  | select($gd)),
    ("external-dns"       | select($ed or ($k | index("DNSEndpoint")))),
    ("external-secrets"   | select($k | any(test("^(ExternalSecret|ClusterExternalSecret|SecretStore|ClusterSecretStore|PushSecret)$")))),
    ("secrets-store-csi"  | select($k | index("SecretProviderClass"))),
    ("secrets"            | select($sr or ($k | index("Secret")))),
    ("security-context"   | select($sc)),
    ("autoscaling"        | select($k | any(test("^(HorizontalPodAutoscaler|VerticalPodAutoscaler|ScaledObject)$")))),
    ("disruption-budget"  | select($k | index("PodDisruptionBudget")))
  ]')

jq -n \
  --arg cd "$CHART_DIR" \
  --arg n "$name" \
  --arg v "$version" \
  --argjson pk "$pod_kinds_json" \
  --argjson k "$kinds_json" \
  --argjson sig "$signals_json" \
  --argjson tpls "$templates_buf" \
  --argjson aht "$already_has_tests" \
  --argjson tls "$tls_refs" \
  --argjson vk "$values_keys_json" \
  '{
    chart_dir: $cd,
    name: $n,
    version: $v,
    pod_owning_kinds: $pk,
    kinds: $k,
    signals: $sig,
    templates: $tpls,
    already_has_helm_tests: $aht,
    tls_references_found: $tls,
    values_keys: $vk
  }'
