#!/usr/bin/env bats

setup() {
  bats_require_minimum_version 1.5.0
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SKILL="$ENGINE/skills/helm-testgrid-matrix"
  [ -d "$SKILL" ] || SKILL="$(cd "$ENGINE/.." && pwd)"
  SCAN="$SKILL/scripts/introspect-chart.sh"
  CHART="$BATS_TEST_TMPDIR/our chart"
  mkdir -p "$CHART/templates"
  printf 'name: example\nversion: 1.0.0\n' > "$CHART/Chart.yaml"
  printf 'networkPolicy: {enabled: false}\nrbac: {create: false}\npodDisruptionBudget: {enabled: false}\n' > "$CHART/values.yaml"
  cat > "$CHART/templates/resources.yaml" <<'EOF'
{{- if .Values.networkPolicy.enabled }}
kind: NetworkPolicy
{{- end }}
---
{{- if .Values.rbac.create }}
kind: ClusterRole
{{- end }}
---
{{- if .Values.podDisruptionBudget.enabled }}
kind: PodDisruptionBudget
{{- end }}
EOF
}

@test "values-map mode emits a typed draft and leaves chart and JSON profile alone" {
  run bash "$SCAN" "$CHART" --values-map
  [ "$status" -eq 0 ]
  yq -o=json '.' <<< "$output" | jq -e '
    .schema_version == 1 and .intents == {
      "networkPolicy.enable": {"path":"networkPolicy.enabled", "value":true},
      "rbac.create": {"path":"rbac.create", "value":true},
      "pdb.enable": {"path":"podDisruptionBudget.enabled", "value":true}
    } and (.unsupported | length > 0)'
  [ "$(find "$CHART" -type f | wc -l)" -eq 3 ]
  run bash "$SCAN" "$CHART"
  [ "$status" -eq 0 ]
  jq -e '.name == "example" and .signals == ["network-policy","disruption-budget"] and
    (has("intents") | not)' <<< "$output"
}

@test "draft without values has explicit gaps even for referenced keys" {
  printf '# no defaults\n' > "$CHART/values.yaml"
  run bash "$SCAN" "$CHART" --values-map
  [ "$status" -eq 0 ]
  yq -o=json '.' <<< "$output" | jq -e '.intents == {} and
    any(.unsupported[]; .intent == "pdb.enable" and (.reason | length > 0))'
}

@test "draft rejects malformed values with no partial output" {
  printf 'missing: [end\n' > "$CHART/values.yaml"
  run --separate-stderr bash "$SCAN" "$CHART" --values-map
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *values.yaml* ]]
}
