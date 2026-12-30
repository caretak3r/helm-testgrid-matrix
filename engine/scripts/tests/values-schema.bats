#!/usr/bin/env bats
# Only the client-side render uses real Helm. All cluster operations are stubs.

setup() {
  local scripts="$BATS_TEST_TMPDIR/scripts" bin="$BATS_TEST_TMPDIR/bin" tool
  export PROJECT_DIR="$BATS_TEST_TMPDIR/project" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export CALLS="$BATS_TEST_TMPDIR/calls" KEEP_ON_FAILURE=0
  REAL_HELM=$(command -v helm)
  export REAL_HELM PATH="$bin:$PATH"
  RUNNER="$scripts/run-scenario.sh"
  SCENARIO="$PROJECT_DIR/scenario.yaml"
  CHART="$PROJECT_DIR/my chart"
  mkdir -p "$scripts" "$bin" "$CHART/templates" "$PROJECT_DIR/chart-test"
  cp -f "$BATS_TEST_DIRNAME/../run-scenario.sh" "$RUNNER"
  ln -s "$BATS_TEST_DIRNAME/../lib" "$scripts/lib"
  ln -s "$BATS_TEST_DIRNAME/../../asserts" "$BATS_TEST_TMPDIR/asserts"
  ln -s "$BATS_TEST_DIRNAME/../../defaults" "$BATS_TEST_TMPDIR/defaults"
  cat > "$bin/record" <<'EOF'
#!/bin/sh
echo "${0##*/} $*" >> "$CALLS"
EOF
  for tool in cluster-up cluster-down apply-scenario; do
    ln -s "$bin/record" "$scripts/$tool.sh"
  done
  for tool in kind kubectl minikube docker; do
    ln -s "$bin/record" "$bin/$tool"
  done
  cat > "$bin/helm" <<'EOF'
#!/bin/sh
echo "helm $*" >> "$CALLS"
case "$1" in
  template)
    printf '%s\n' "$@" > "$CALLS.template"
    exec "$REAL_HELM" "$@" ;;
  show) echo '{}' ;;
  --kube-context)
    if [ "$3" = status ]; then echo '{"info":{"status":"deployed"}}'; fi
    if [ "$3" = upgrade ]; then printf '%s\n' "$@" > "$CALLS.install"; fi ;;
esac
EOF
  chmod +x "$bin/record" "$bin/helm"
  printf 'apiVersion: v2\nname: demo\nversion: 0.1.0\n' > "$CHART/Chart.yaml"
  echo 'replicas: 1' > "$CHART/values.yaml"
  echo '{"type":"object","required":["replicas"],"properties":{"replicas":{"type":"integer","minimum":1}}}' > "$CHART/values.schema.json"
  cat > "$SCENARIO" <<'EOF'
id: schema-test
cluster: {provider: kind}
product: {chart: my chart, release: demo, namespace: shop}
asserts: [{type: helm-status-deployed}]
EOF
}

@test "schema mismatch stops before cluster access, including teardown, and records a terminal cause" {
  echo 'replicas: 0' > "$PROJECT_DIR/bad values.yaml"
  yq -i '.product.values = "bad values.yaml"' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [[ "$output" == *schema-mismatch* ]]
  [ "$(cat "$CALLS")" = "helm template demo $CHART --namespace shop -f $PROJECT_DIR/bad values.yaml" ]
  yq -o=json '.' "$REPORTS_DIR"/*/result.yaml | jq -e '
    .status == "FAIL" and .fail_stage == "schema-mismatch" and
    (.fail_msg | contains("values.schema.json")) and .finished_at and
    (.duration_s >= 0) and (.asserts == [])'
  grep -q replicas "$REPORTS_DIR"/*/artifacts/logs/schema-mismatch.log
}

@test "schema validation includes defaults even without overrides" {
  echo 'replicas: false' > "$CHART/values.yaml"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  yq -e '.fail_stage == "schema-mismatch"' "$REPORTS_DIR"/*/result.yaml
  [ "$(wc -l < "$CALLS")" -eq 1 ]
}

@test "preflight and install share ordered files, resolved intents and typed overrides" {
  echo 'replicas: 0' > "$PROJECT_DIR/first.yaml"
  echo 'replicas: 2' > "$PROJECT_DIR/second.yaml"
  printf 'schema_version: 1\nintents:\n  scale: {path: replicas, value: 0}\n' > "$PROJECT_DIR/chart-test/values-map.yaml"
  yq -i '.product.values = ["first.yaml","second.yaml"] |
    .product.intents = {"scale":true} | .product.set = {"replicas":3}' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [ "$(head -1 "$CALLS")" = "helm template demo $CHART --namespace shop -f $PROJECT_DIR/first.yaml -f $PROJECT_DIR/second.yaml --set-json replicas=0 --set-json replicas=3" ]
  [ "$(sed -n '/^-f$/,$p' "$CALLS.template")" = "$(sed -n '/^-f$/,$p' "$CALLS.install")" ]
  yq -e '.status == "PASS"' "$REPORTS_DIR"/*/result.yaml
}

@test "a quoted numeric override fails the integer schema" {
  yq -i '.product.set = {"replicas":"3"}' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  yq -e '.fail_stage == "schema-mismatch"' "$REPORTS_DIR"/*/result.yaml
  [ ! -e "$CALLS.install" ]
}

@test "a chart without a schema renders once for drift without enforcing a schema gate" {
  mv -f "$CHART/values.schema.json" "$BATS_TEST_TMPDIR/unused.json"
  echo 'replicas: 0' > "$CHART/values.yaml"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^helm template ' "$CALLS")" -eq 1 ]
  [ "$(head -1 "$CALLS")" = "helm template demo $CHART --namespace shop" ]
  [ -s "$CALLS.install" ]
}

@test "malformed YAML fails before cluster access without claiming a schema mismatch" {
  echo 'replicas: [' > "$PROJECT_DIR/broken.yaml"
  yq -i '.product.values = "broken.yaml"' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  yq -e '.status == "FAIL" and .fail_stage == "values-preflight"' "$REPORTS_DIR"/*/result.yaml
  [ "$(wc -l < "$CALLS")" -eq 1 ]
}

@test "a template that requires a live lookup still reaches install after validation" {
  cat > "$CHART/templates/lookup.yaml" <<'EOF'
{{ if not (lookup "v1" "Namespace" "" .Release.Namespace) }}{{ fail "namespace unavailable" }}{{ end }}
EOF
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN:"* ]]
  [ -s "$CALLS.template" ]
  [ -s "$CALLS.install" ]
}
