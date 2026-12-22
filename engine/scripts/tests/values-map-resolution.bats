#!/usr/bin/env bats
# Exercise the runner and its replay bundle without a Kubernetes context.

setup() {
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SAMPLE="$ENGINE/../examples/sample-product-chart/chart-test"
  # The skill mirror shares the checkout's sample project.
  [ -d "$SAMPLE" ] || SAMPLE="$ENGINE/../../../../examples/sample-product-chart/chart-test"
  export PROJECT_DIR="$BATS_TEST_TMPDIR/project" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export CALLS="$BATS_TEST_TMPDIR/calls" ARGV="$BATS_TEST_TMPDIR/argv"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  local scripts="$BATS_TEST_TMPDIR/scripts" bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$scripts" "$bin" "$PROJECT_DIR/chart" "$PROJECT_DIR/chart-test/scenarios"
  RUNNER="$scripts/run-scenario.sh"
  cp -f "$ENGINE/scripts/run-scenario.sh" "$RUNNER"
  ln -s "$ENGINE/scripts/lib" "$scripts/lib"
  ln -s "$ENGINE/asserts" "$BATS_TEST_TMPDIR/asserts"
  cat > "$bin/record" <<'EOF'
#!/bin/sh
echo "$0 $*" >> "$CALLS"
EOF
  for script in cluster-up cluster-down apply-scenario; do
    ln -s "$bin/record" "$scripts/$script.sh"
  done
  for tool in kind minikube kubectl docker; do
    ln -s "$bin/record" "$bin/$tool"
  done
  cat > "$bin/helm" <<'EOF'
#!/bin/sh
echo "helm $*" >> "$CALLS"
case " $* " in
  *" upgrade "*) printf '%s\n' "$@" > "$ARGV" ;;
  *" show values "*) echo '{}' ;;
  *" status "*) echo '{"info":{"status":"deployed"}}' ;;
esac
EOF
  chmod +x "$bin/"*
  SCENARIO="$PROJECT_DIR/chart-test/scenarios/smoke.yaml"
  MAP="$PROJECT_DIR/chart-test/values-map.yaml"
  cp -f "$SAMPLE/scenarios/capability/values-map-intent-smoke.yaml" "$SCENARIO"
}

@test "intents require a map before any cluster command" {
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"scenario 'values-map-intent-smoke' uses product.intents but $MAP does not exist"* ]]
  [[ "$output" == *"No cluster will be created"* ]]
  [ ! -e "$CALLS" ]
}

@test "an unknown intent fails even alongside a declared gap" {
  cp -f "$SAMPLE/values-map.yaml" "$MAP"
  yq -i '.product.intents = {"pdb.enable": true, "missing.setting": true}' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"intent 'missing.setting' not present in values-map (never guess silently)"* ]]
  [[ "$output" == *"No cluster will be created"* ]]
  [ ! -e "$CALLS" ]
}

@test "unsupported intents leave a complete SKIP and the declared reason" {
  cp -f "$SAMPLE/values-map.yaml" "$MAP"
  yq -i '.product.intents."pdb.enable" = true' "$SCENARIO"
  yq -i '.unsupported[0].reason = "no PDB: chart says \"unsupported\""' "$MAP"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"==> SKIP: intent 'pdb.enable' declared unsupported: no PDB: chart says \"unsupported\""* ]]
  [ ! -e "$CALLS" ]
  local result
  result=$(find "$REPORTS_DIR" -name result.yaml)
  [ "$(yq '.status' "$result")" = SKIP ]
  [ "$(yq '.scenario_id' "$result")" = values-map-intent-smoke ]
  yq -e '.started_at and .finished_at and ((.asserts | length) == 0)' "$result"
  [ "$(yq '.fail_msg' "$result")" = "intent 'pdb.enable' unsupported by this chart: no PDB: chart says \"unsupported\"" ]
}

@test "a SKIP records all requested gaps without copying overrides or unrequested gaps" {
  cp -f "$SAMPLE/values-map.yaml" "$MAP"
  yq -i '.unsupported += [
    {"intent":"off","reason":"no"},
    {"intent":"custom.mode","reason":"ambiguous paths: a, b\nstatus: FAIL"},
    {"intent":"unused","reason":"not requested"}
  ]' "$MAP"
  yq -i '.product.intents = {"ingress.enable":true,"off":false,"custom.mode":"private-input"}' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [ ! -e "$CALLS" ]
  local result
  result=$(find "$REPORTS_DIR" -name result.yaml)
  yq -o=json '.' "$result" | jq -e '
    .status == "SKIP" and .asserts == [] and .unsupported_intents == [
      {"intent":"off","reason":"no"},
      {"intent":"custom.mode","reason":"ambiguous paths: a, b\nstatus: FAIL"}
    ]'
  run grep -F 'private-input' "$result"
  [ "$status" -eq 1 ]
}

@test "values files precede intents and explicit sets win in Helm and replay" {
  cp -f "$SAMPLE/values-map.yaml" "$MAP"
  echo 'other: first' > "$PROJECT_DIR/a.yaml"
  echo 'other: last' > "$PROJECT_DIR/b.yaml"
  yq -i '.product.values = ["a.yaml", "b.yaml"] | .product.set = {"ingress.enabled": false}' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [ "$(sed -n '/^-f$/,$p' "$ARGV")" = "$(printf '%s\n' \
    -f "$PROJECT_DIR/a.yaml" -f "$PROJECT_DIR/b.yaml" \
    --set-json ingress.enabled=true --set-json 'ingress.className="nginx"' --set-json ingress.enabled=false)" ]

  local bundle
  bundle=$(find "$REPORTS_DIR" -name artifacts -type d)
  yq -o=json '.helm_values' "$bundle/applied-overrides.yaml" |
    jq -e '.other == "last" and ."ingress.enabled" == false and ."ingress.className" == "nginx"'
  yq -e '.product | has("intents") | not' "$bundle/scenario.yaml"
  run env PROJECT_DIR="$bundle" bash "$ENGINE/scripts/apply-scenario.sh" "$bundle/scenario.yaml"
  [ "$status" -eq 0 ]
  [ "$(grep '^ingress\.' "$ARGV")" = $'ingress.enabled=false\ningress.className="nginx"' ]
}

@test "only literal true selects a map default and JSON types survive" {
  cat > "$MAP" <<'EOF'
schema_version: 1
intents:
  off: {path: feature.enabled, value: false}
  count: {path: replicas, value: 3}
  label: {path: 'labels.a\.b', value: ignored}
  flag: {path: debug, value: true}
  name: {path: displayName, value: "3"}
EOF
  yq -i '.product.intents = {"off": true, "count": true, "label": "true", "flag": false, "name": true}' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [ "$(awk 'prev=="--set-json" {print} {prev=$0}' "$ARGV")" = "$(printf '%s\n' \
    feature.enabled=false replicas=3 'labels.a\.b="true"' debug=false 'displayName="3"')" ]
}

@test "without intents the runner needs no map and preserves the original argv" {
  yq -i 'del(.product.intents)' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  grep -q '/cluster-up.sh' "$CALLS"
  [ "$(sed -n '/^upgrade$/,$p' "$ARGV")" = "$(printf '%s\n' upgrade --install sample \
    "$PROJECT_DIR/./chart" --namespace sample --create-namespace --wait --timeout 5m)" ]
}

@test "a malformed target cannot split a mapping into extra Helm arguments" {
  cp -f "$SAMPLE/values-map.yaml" "$MAP"
  yq -i '.intents."ingress.enable".path = "ingress.enabled\nother"' "$MAP"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"invalid path for ingress.enable"* ]]
  [ ! -e "$CALLS" ]
}

@test "invalid map versions fail the sweep once per project and stop direct runs" {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema unavailable"
  cp -f "$SAMPLE/values-map.yaml" "$MAP"
  cp -f "$SCENARIO" "$PROJECT_DIR/chart-test/scenarios/second.yaml"
  yq -i '.schema_version = 2' "$MAP"
  run bash "$ENGINE/scripts/sweep-scenarios.sh" --root "$PROJECT_DIR"
  [ "$status" -eq 1 ]
  [ "$(grep -Fc "FAIL: $MAP" <<< "$output")" -eq 1 ]
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"values-map.yaml"* ]]
  [ ! -e "$CALLS" ]
}

@test "project v2 overrides the default values map before cluster access" {
  echo 'schema_version: 2' > "$PROJECT_DIR/helm-testgrid-matrix.yaml"
  echo 'values_map: custom map.yaml' >> "$PROJECT_DIR/helm-testgrid-matrix.yaml"
  cp -f "$SAMPLE/values-map.yaml" "$MAP"
  yq -i '.product.intents = {"pdb.enable": true}' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"custom map.yaml does not exist"* ]]
  [ ! -e "$CALLS" ]
  cp -f "$MAP" "$PROJECT_DIR/custom map.yaml"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SKIP: intent 'pdb.enable' declared unsupported"* ]]
  [ ! -e "$CALLS" ]
}
