#!/usr/bin/env bats
# chart-scan.bats — chart scan: template-kind signals + signal-to-primer map
# (bead 3g7.5). Hermetic: reads template source only, no helm and no cluster.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ENGINE_DIR="$(cd "$TESTS_DIR/../.." && pwd)"
  # Canonical tree: engine/skills/helm-testgrid-matrix. Vendored copy: one level up.
  SKILL_DIR="$ENGINE_DIR/skills/helm-testgrid-matrix"
  [ -d "$SKILL_DIR" ] || SKILL_DIR="$(cd "$ENGINE_DIR/.." && pwd)"
  SCAN="$SKILL_DIR/scripts/scan-chart.sh"
  MAP="$SKILL_DIR/references/signals.yaml"

  CHART="$(mktemp -d "${BATS_TMPDIR:-/tmp}/chart-scan-XXXXX")"
  mkdir -p "$CHART/templates"
  printf 'name: demo\nversion: 0.1.0\n' > "$CHART/Chart.yaml"
}

teardown() {
  rm -rf "$CHART"
}

# An Ingress that the default render would hide.
gated_ingress() {
  cat > "$CHART/templates/ingress.yaml" <<'EOF'
{{- if .Values.ingress.enabled }}
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: demo
{{- end }}
EOF
}

tier_of() {
  jq -r --arg p "$1" '.integrations[] | select(.primer == $p) | .tier' <<<"$output"
}

@test "an Ingress disabled by default still fans out to the ingress primers" {
  gated_ingress
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["ingress"]' ]
  jq -e '[.integrations[].primer] as $p
    | all("ingress-controllers/nginx-ingress", "ingress-controllers/kong",
          "networking/ingress-lb/aws-load-balancer-controller",
          "networking/ingress-lb/azure-lb"; IN($p[]))' <<<"$output"
}

@test "cloud-only primers are authored-only, kind-runnable primers are live" {
  gated_ingress
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(tier_of networking/ingress-lb/aws-load-balancer-controller)" = "authored-only" ]
  [ "$(tier_of networking/ingress-lb/azure-lb)" = "authored-only" ]
  [ "$(tier_of ingress-controllers/kong)" = "live" ]
}

@test "a chart with nothing to integrate yields an empty plan" {
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: demo\n' > "$CHART/templates/cm.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.kinds, .signals, .integrations]' <<<"$output")" = '[["ConfigMap"],[],[]]' ]
}

@test "every signal resolves in the map, and a shared primer is listed once" {
  cat > "$CHART/templates/workload.yaml" <<'EOF'
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: demo
spec:
  volumeClaimTemplates:
    - metadata:
        name: data
EOF
  # Kinds after the first document in a file must still be found.
  cat > "$CHART/templates/net.yaml" <<'EOF'
apiVersion: v1
kind: Service
spec:
  type: {{ .Values.service.type }}
---
{{- if .Values.ingress.enabled }}
apiVersion: networking.k8s.io/v1
kind: Ingress
spec:
  tls: []
{{- end }}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = \
    '["ingress","gateway-api","network-policy","persistent-storage","load-balancer","workload","tls"]' ]
  [ "$(jq -c '[.integrations[] | select(.primer == "networking/ingress-lb/aws-load-balancer-controller") | .signals]' <<<"$output")" = \
    '[["ingress","gateway-api","load-balancer"]]' ]
}

@test "signals.yaml and the primer tree name the same primers" {
  primers="$(cd "$SKILL_DIR/references/integrations" && find . -name '*.md' | sed 's|^\./||; s|\.md$||' | sort)"
  mapped="$(yq '.signals[][]' "$MAP" | sort -u)"
  diff <(echo "$primers") <(echo "$mapped")
  # authored_only may only name mapped primers
  [ "$(comm -23 <(yq '.authored_only[]' "$MAP" | sort) <(echo "$mapped"))" = "" ]
}
