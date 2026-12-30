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
    | all("ingress-controllers/nginx-ingress", "ingress-controllers/f5-nginx-ingress",
          "ingress-controllers/kong",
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
  [ "$(jq -c '[.integrations[] | select(.primer == "gateway-api/nginx-gateway-fabric") | .signals]' <<<"$output")" = \
    '[["gateway-api"]]' ]
}

@test "operator scrape kinds map to the prometheus primers, not alertmanager" {
  cat > "$CHART/templates/monitor.yaml" <<'EOF'
{{- if .Values.metrics.serviceMonitor.enabled }}
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
---
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
{{- end }}
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["prometheus-operator"]' ]
  [ "$(jq -c '[.integrations[].primer]' <<<"$output")" = \
    '["observability/kube-prometheus-stack","observability/thanos"]' ]
}

@test "alert rules and routes map to alertmanager" {
  cat > "$CHART/templates/alerts.yaml" <<'EOF'
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
---
apiVersion: monitoring.coreos.com/v1alpha1
kind: AlertmanagerConfig
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["prometheus-operator","alerting"]' ]
  [ "$(jq -c '[.integrations[] | select(.primer == "observability/alertmanager") | .signals]' <<<"$output")" = \
    '[["alerting"]]' ]
  [ "$(tier_of observability/alertmanager)" = "live" ]
}

@test "a grafana_dashboard label keyed from values maps to the grafana primer" {
  printf 'dashboards:\n  label: grafana_dashboard\n' > "$CHART/values.yaml"
  cat > "$CHART/templates/dashboard.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  labels:
    {{ .Values.dashboards.label }}: "1"
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["grafana-dashboard"]' ]
  [ "$(jq -c '[.integrations[].primer]' <<<"$output")" = '["observability/grafana"]' ]
}

@test "an external-dns annotation in a helper, or a DNSEndpoint, maps to external-dns" {
  cat > "$CHART/templates/_helpers.tpl" <<'EOF'
{{- define "demo.dnsAnnotations" -}}
external-dns.alpha.kubernetes.io/hostname: {{ .Values.dns.hostname | quote }}
{{- end }}
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["external-dns"]' ]
  [ "$(jq -c '[.integrations[].primer]' <<<"$output")" = '["networking/external-dns"]' ]

  rm "$CHART/templates/_helpers.tpl"
  printf 'apiVersion: externaldns.k8s.io/v1alpha1\nkind: DNSEndpoint\n' > "$CHART/templates/dns.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["external-dns"]' ]
}

@test "ExternalSecret and SecretStore map to the external-secrets primer" {
  cat > "$CHART/templates/secrets.yaml" <<'EOF'
{{- if .Values.externalSecrets.enabled }}
apiVersion: external-secrets.io/v1
kind: SecretStore
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
{{- end }}
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["external-secrets"]' ]
  [ "$(jq -c '[.integrations[].primer]' <<<"$output")" = '["security/external-secrets"]' ]
}

@test "a SecretProviderClass maps to the secrets-store-csi primer" {
  cat > "$CHART/templates/spc.yaml" <<'EOF'
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata:
  name: demo
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["secrets-store-csi"]' ]
  [ "$(jq -c '[.integrations[].primer]' <<<"$output")" = '["security/secrets-store-csi"]' ]
}

@test "near-miss evidence triggers none of the add-on signals" {
  # Annotation scraping is not the operator, grafana_folder is not the sidecar
  # label, and commented-out values are not a contract.
  cat > "$CHART/values.yaml" <<'EOF'
service:
  annotations: {}
  # external-dns.alpha.kubernetes.io/hostname: demo.example.com
# dashboards.label: grafana_dashboard
EOF
  cat > "$CHART/templates/app.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
spec:
  template:
    metadata:
      annotations:
        prometheus.io/scrape: "true"
---
apiVersion: v1
kind: ConfigMap
metadata:
  annotations:
    grafana_folder: Demo
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["workload"]' ]
}

@test "a Secret, secretKeyRef, envFrom secretRef or secret volume maps to the secrets signal" {
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: demo\n' > "$CHART/templates/secret.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["secrets"]' ]
  [ "$(jq -c '[.integrations[].primer]' <<<"$output")" = '["security/external-secrets"]' ]

  rm "$CHART/templates/secret.yaml"
  cat > "$CHART/templates/app.yaml" <<'EOF'
apiVersion: v1
kind: Pod
spec:
  containers:
    - name: app
      env:
        - name: PASSWORD
          valueFrom:
            secretKeyRef:
              name: db
              key: password
EOF
  run bash "$SCAN" "$CHART"
  [ "$(jq -c '.signals' <<<"$output")" = '["secrets"]' ]

  printf 'apiVersion: v1\nkind: Pod\nspec:\n  containers:\n    - name: app\n      envFrom:\n        - secretRef:\n            name: db\n' > "$CHART/templates/app.yaml"
  run bash "$SCAN" "$CHART"
  [ "$(jq -c '.signals' <<<"$output")" = '["secrets"]' ]

  printf 'apiVersion: v1\nkind: Pod\nspec:\n  volumes:\n    - name: certs\n      secret:\n        secretName: db\n' > "$CHART/templates/app.yaml"
  run bash "$SCAN" "$CHART"
  [ "$(jq -c '.signals' <<<"$output")" = '["secrets"]' ]
}

@test "secret-looking names and values do not trigger the secrets signal" {
  printf 'secret:\n  enabled: true\n# secretKeyRef\n' > "$CHART/values.yaml"
  cat > "$CHART/templates/cm.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: secret-config
  # secretRef: not a reference
data:
  note: a secret ingredient
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '[]' ]
}

@test "a securityContext that sets something maps to the policy primers" {
  cat > "$CHART/templates/app.yaml" <<'EOF'
apiVersion: v1
kind: Pod
spec:
  containers:
    - name: app
      securityContext:
        runAsNonRoot: true
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["security-context"]' ]
  [ "$(jq -c '[.integrations[].primer]' <<<"$output")" = '["policy/kyverno","policy/opa-gatekeeper"]' ]

  printf 'apiVersion: v1\nkind: Pod\nspec:\n  securityContext: { runAsUser: 1000 }\n' > "$CHART/templates/app.yaml"
  run bash "$SCAN" "$CHART"
  [ "$(jq -c '.signals' <<<"$output")" = '["security-context"]' ]
}

@test "a value-driven securityContext counts only when values.yaml sets it" {
  cat > "$CHART/templates/app.yaml" <<'EOF'
apiVersion: v1
kind: Pod
spec:
  securityContext:
    {{- toYaml .Values.podSecurityContext | nindent 4 }}
  containers:
    - name: app
      securityContext: {{- toYaml .Values.securityContext | nindent 8 }}
EOF
  printf 'podSecurityContext: {}\nsecurityContext: {}\n' > "$CHART/values.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '[]' ]

  printf 'podSecurityContext: {}\nsecurityContext:\n  runAsNonRoot: true\n' > "$CHART/values.yaml"
  run bash "$SCAN" "$CHART"
  [ "$(jq -c '.signals' <<<"$output")" = '["security-context"]' ]
}

@test "an empty or commented securityContext does not trigger security-context" {
  cat > "$CHART/templates/app.yaml" <<'EOF'
apiVersion: v1
kind: Pod
spec:
  securityContext: {}
  containers:
    - name: app
      # securityContext:
      #   runAsNonRoot: true
      securityContext: {}
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '[]' ]
}

@test "HPA, VPA and KEDA ScaledObject map to the autoscaling signal" {
  for kind in HorizontalPodAutoscaler VerticalPodAutoscaler ScaledObject; do
    printf 'apiVersion: v1\nkind: %s\n' "$kind" > "$CHART/templates/scale.yaml"
    run bash "$SCAN" "$CHART"
    [ "$status" -eq 0 ]
    [ "$(jq -c '.signals' <<<"$output")" = '["autoscaling"]' ]
  done
  # No primer fits autoscaling yet, so the plan has none.
  [ "$(jq -c '.integrations' <<<"$output")" = '[]' ]
}

@test "autoscaling values without an autoscaler template do not trigger autoscaling" {
  printf 'autoscaling:\n  enabled: false\n  minReplicas: 1\n' > "$CHART/values.yaml"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: autoscaling-notes\n' > "$CHART/templates/cm.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '[]' ]
}

@test "OpenTelemetry Operator objects map to the opentelemetry-collector primer" {
  cat > "$CHART/templates/otel.yaml" <<'EOF'
apiVersion: opentelemetry.io/v1beta1
kind: OpenTelemetryCollector
---
apiVersion: opentelemetry.io/v1alpha1
kind: Instrumentation
EOF
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["opentelemetry"]' ]
  [ "$(jq -c '[.integrations[].primer]' <<<"$output")" = '["observability/opentelemetry-collector"]' ]
  [ "$(tier_of observability/opentelemetry-collector)" = "live" ]
}

@test "a PodDisruptionBudget maps to the disruption-budget signal" {
  printf 'apiVersion: policy/v1\nkind: PodDisruptionBudget\n' > "$CHART/templates/pdb.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '["disruption-budget"]' ]
  [ "$(jq -c '.integrations' <<<"$output")" = '[]' ]
}

@test "a disruption budget value without a PodDisruptionBudget template does not trigger disruption-budget" {
  printf 'podDisruptionBudget:\n  enabled: false\n' > "$CHART/values.yaml"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: pdb\n' > "$CHART/templates/cm.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.signals' <<<"$output")" = '[]' ]
}

@test "signals.yaml and the primer tree name the same primers" {
  primers="$(cd "$SKILL_DIR/references/integrations" && find . -name '*.md' | sed 's|^\./||; s|\.md$||' | sort)"
  mapped="$(yq '.signals[][]' "$MAP" | sort -u)"
  diff <(echo "$primers") <(echo "$mapped")
  # authored_only may only name mapped primers
  [ "$(comm -23 <(yq '.authored_only[]' "$MAP" | sort) <(echo "$mapped"))" = "" ]
}

@test "a comment-only template does not stop the scan or hide the other templates" {
  printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: demo\n' > "$CHART/templates/deployment.yaml"
  printf '# nothing to render here\n' > "$CHART/templates/notes.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.kinds' <<<"$output")" = '["Deployment"]' ]
  [ "$(jq -c '.signals' <<<"$output")" = '["workload"]' ]
}

@test "a chart whose only template has no top-level kind scans cleanly with no kinds" {
  printf '{{- include "demo.thing" . }}\n' > "$CHART/templates/thing.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.kinds, .signals, .integrations]' <<<"$output")" = '[[],[],[]]' ]
}

@test "a kind nested in a List wrapper is not read as a top-level kind" {
  printf 'apiVersion: v1\nkind: List\nitems:\n  - kind: ConfigMap\n    metadata:\n      name: demo\n' > "$CHART/templates/list.yaml"
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.kinds, .signals, .integrations]' <<<"$output")" = '[["List"],[],[]]' ]
}
