#!/usr/bin/env bats
# values-list.bats — product.values accepts a string or an ordered list of files.
#
# Drives run-scenario.sh and apply-scenario.sh with stubbed kind/helm/kubectl and
# asserts on the recorded helm argv and on the artifact bundle.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ENGINE_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"

  WORK_DIR="$(mktemp -d)"
  export REPORTS_DIR="$WORK_DIR/reports"
  mkdir -p "$REPORTS_DIR"
  HELM_ARGV="$WORK_DIR/helm-upgrade.argv"
  CLUSTER_UP_MARKER="$WORK_DIR/cluster-up.called"
  export HELM_ARGV CLUSTER_UP_MARKER

  # run-scenario.sh copy with stubbed sibling scripts; ASSERTS_DIR is $SCRIPT_DIR/../asserts
  FAKE_SCRIPTS="$WORK_DIR/scripts"
  mkdir -p "$FAKE_SCRIPTS/lib"
  cp "$SCRIPTS_DIR/run-scenario.sh" "$FAKE_SCRIPTS/"
  for f in "$SCRIPTS_DIR/lib/"*; do
    ln -sf "$f" "$FAKE_SCRIPTS/lib/$(basename "$f")"
  done
  ln -sf "$ENGINE_DIR/asserts" "$WORK_DIR/asserts"
  printf '#!/usr/bin/env bash\ntouch "$CLUSTER_UP_MARKER"\nexit 0\n' > "$FAKE_SCRIPTS/cluster-up.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_SCRIPTS/cluster-down.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_SCRIPTS/apply-scenario.sh"
  chmod +x "$FAKE_SCRIPTS/"*.sh

  STUB_BIN="$WORK_DIR/bin"
  mkdir -p "$STUB_BIN"
  # helm: record the argv of the install call; empty chart defaults for `show values`
  cat > "$STUB_BIN/helm" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "upgrade" ]; then printf '%s\n' "$@" > "$HELM_ARGV"; exit 0; fi
done
[ "${1:-}" = "show" ] && echo "{}"
exit 0
EOF
  cat > "$STUB_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  cat > "$STUB_BIN/kind" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$STUB_BIN/"*
  export PATH="$STUB_BIN:$PATH"

  PROJECT="$WORK_DIR/project"
  mkdir -p "$PROJECT/chart" "$PROJECT/values/a" "$PROJECT/values/b" "$WORK_DIR/elsewhere"
  printf 'apiVersion: v2\nname: test-chart\nversion: 0.1.0\n' > "$PROJECT/chart/Chart.yaml"
  printf 'x: 1\ny: base\n' > "$PROJECT/values/base.yaml"
  printf 'x: 2\n' > "$WORK_DIR/elsewhere/ci.yaml"
  printf 'from: a\n' > "$PROJECT/values/a/values.yaml"
  printf 'from: b\n' > "$PROJECT/values/b/values.yaml"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK_DIR/ok.sh"
  chmod +x "$WORK_DIR/ok.sh"
}

teardown() {
  rm -rf "$WORK_DIR" 2>/dev/null || true
}

# write_scenario <id> <values-yaml-fragment> [set-yaml-fragment]
write_scenario() {
  cat > "$PROJECT/scenario.yaml" <<YAML
id: $1
cluster:
  provider: kind
product:
  chart: chart
  release: rel
  namespace: ns
  values: $2
${3:+  set: $3}
asserts:
  - type: smoke-script
    path: $WORK_DIR/ok.sh
YAML
}

run_scenario() {
  run env PROJECT_DIR="$PROJECT" bash "$FAKE_SCRIPTS/run-scenario.sh" "$PROJECT/scenario.yaml"
}

report_dir() {
  find "$REPORTS_DIR" -maxdepth 1 -type d -name "scenario-$1-*" | head -1
}

# Values that follow -f in the recorded argv, one per line, in order.
recorded_values() {
  awk 'prev == "-f" { print } { prev = $0 }' "$HELM_ARGV"
}

@test "list form: one -f per file in declared order, all before --set-json" {
  write_scenario values-list "[values/base.yaml, $WORK_DIR/elsewhere/ci.yaml]" "{foo: bar}"
  run_scenario
  [ -f "$HELM_ARGV" ]

  run recorded_values
  [ "${lines[0]}" = "$PROJECT/values/base.yaml" ]
  [ "${lines[1]}" = "$WORK_DIR/elsewhere/ci.yaml" ]
  [ "${#lines[@]}" -eq 2 ]

  last_f=$(grep -n '^-f$' "$HELM_ARGV" | tail -1 | cut -d: -f1)
  first_set=$(grep -n '^--set-json$' "$HELM_ARGV" | head -1 | cut -d: -f1)
  [ -n "$first_set" ]
  [ "$last_f" -lt "$first_set" ]
}

@test "string form: install argv is unchanged (exactly one -f)" {
  write_scenario values-string "values/base.yaml"
  run_scenario
  [ -f "$HELM_ARGV" ]

  actual=$(sed -n '/^upgrade$/,$p' "$HELM_ARGV" | tr '\n' ' ')
  expected="upgrade --install rel $PROJECT/chart --namespace ns --create-namespace --wait --timeout 5m -f $PROJECT/values/base.yaml "
  [ "$actual" = "$expected" ]
}

@test "missing second values file fails before any cluster is created and names the file" {
  write_scenario values-missing "[values/base.yaml, values/missing.yaml]"
  run_scenario
  [ "$status" -ne 0 ]
  [[ "$output" == *"$PROJECT/values/missing.yaml"* ]]
  [ ! -e "$CLUSTER_UP_MARKER" ]
  [ ! -e "$HELM_ARGV" ]
}

@test "bundle: duplicate basenames get distinct fixtures and replay points at the matching file" {
  write_scenario values-dup "[values/a/values.yaml, values/b/values.yaml]"
  run_scenario
  rd=$(report_dir values-dup)
  [ -n "$rd" ]

  [ "$(yq -o=json -I=0 '.product.values' "$rd/artifacts/scenario.yaml")" = '["./fixtures/values.yaml","./fixtures/1-values.yaml"]' ]
  [ "$(yq '.from' "$rd/artifacts/fixtures/values.yaml")" = "a" ]
  [ "$(yq '.from' "$rd/artifacts/fixtures/1-values.yaml")" = "b" ]
}

@test "bundle: string form stays a string" {
  write_scenario values-bundle-str "values/base.yaml"
  run_scenario
  rd=$(report_dir values-bundle-str)
  [ -n "$rd" ]

  [ "$(yq '.product.values | type' "$rd/artifacts/scenario.yaml")" = "!!str" ]
  [ "$(yq '.product.values' "$rd/artifacts/scenario.yaml")" = "./fixtures/base.yaml" ]
  [ -f "$rd/artifacts/fixtures/base.yaml" ]
}

@test "applied-overrides: later values file wins, set wins over values" {
  write_scenario values-merge "[values/base.yaml, $WORK_DIR/elsewhere/ci.yaml]" "{y: from-set}"
  run_scenario
  rd=$(report_dir values-merge)
  [ -n "$rd" ]

  [ "$(yq '.helm_values.x' "$rd/artifacts/applied-overrides.yaml")" = "2" ]
  [ "$(yq '.helm_values.y' "$rd/artifacts/applied-overrides.yaml")" = "from-set" ]
}

@test "apply-scenario.sh: list form passes ordered -f; a missing file is named" {
  write_scenario apply-list "[values/base.yaml, $WORK_DIR/elsewhere/ci.yaml]"
  run env PROJECT_DIR="$PROJECT" bash "$SCRIPTS_DIR/apply-scenario.sh" "$PROJECT/scenario.yaml"
  [ "$status" -eq 0 ]
  run recorded_values
  [ "${lines[0]}" = "$PROJECT/values/base.yaml" ]
  [ "${lines[1]}" = "$WORK_DIR/elsewhere/ci.yaml" ]

  write_scenario apply-missing "[values/base.yaml, values/missing.yaml]"
  run env PROJECT_DIR="$PROJECT" bash "$SCRIPTS_DIR/apply-scenario.sh" "$PROJECT/scenario.yaml"
  [ "$status" -ne 0 ]
  [[ "$output" == *"product.values file missing: $PROJECT/values/missing.yaml"* ]]
}

@test "schema: product.values accepts a string and a non-empty list, rejects an empty list" {
  if ! command -v uv >/dev/null 2>&1; then
    skip "uv not installed"
  fi
  schema="$ENGINE_DIR/templates/scenario.schema.json"
  check() { uv run --quiet --directory "$ENGINE_DIR/testgrid" check-jsonschema --schemafile "$schema" "$1"; }

  write_scenario schema-str "values/base.yaml"
  check "$PROJECT/scenario.yaml"
  write_scenario schema-list "[values/base.yaml, values/a/values.yaml]"
  check "$PROJECT/scenario.yaml"
  write_scenario schema-empty "[]"
  run check "$PROJECT/scenario.yaml"
  [ "$status" -ne 0 ]
}

# Values that follow --set-json in the recorded argv, one per line, in order.
recorded_set_json() {
  awk 'prev == "--set-json" { print } { prev = $0 }' "$HELM_ARGV"
}

SET_FRAGMENT="{a: \"x\ty,z\", s: \"3\", n: 3, 'podAnnotations.example\\.com/x': v}"

assert_set_json_args() {
  run recorded_set_json
  [ "${#lines[@]}" -eq 4 ]
  # tab and comma stay inside one argument, JSON-escaped
  [ "${lines[0]}" = 'a="x\ty,z"' ]
  # YAML string "3" stays a JSON string; integer 3 stays a number
  [ "${lines[1]}" = 's="3"' ]
  [ "${lines[2]}" = 'n=3' ]
  # escaped-dot key passes through unchanged
  [ "${lines[3]}" = 'podAnnotations.example\.com/x="v"' ]
}

@test "set: run-scenario.sh passes tab/comma values, types and escaped-dot keys via --set-json" {
  write_scenario set-json-run "values/base.yaml" "$SET_FRAGMENT"
  run_scenario
  [ -f "$HELM_ARGV" ]
  assert_set_json_args
}

@test "set: apply-scenario.sh passes tab/comma values, types and escaped-dot keys via --set-json" {
  write_scenario set-json-apply "values/base.yaml" "$SET_FRAGMENT"
  run env PROJECT_DIR="$PROJECT" bash "$SCRIPTS_DIR/apply-scenario.sh" "$PROJECT/scenario.yaml"
  [ "$status" -eq 0 ]
  assert_set_json_args
}
