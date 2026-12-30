#!/usr/bin/env bats

setup() {
  SCRIPTS="$BATS_TEST_DIRNAME/.."
  SCHEMA="$SCRIPTS/../templates/scenario.schema.json"
  SCENARIO="$BATS_TEST_TMPDIR/scenario.yaml"
  cat > "$SCENARIO" <<'EOF'
id: secure-ingress
cluster: {provider: kind}
product: {chart: ./chart, release: app, namespace: app}
asserts: [{type: pods-ready, namespace: app}]
EOF
}

validate() {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema required"
  check-jsonschema --schemafile "$SCHEMA" -o JSON "$SCENARIO"
}

@test "both deprecated v1 aliases can coexist with each other and v2 fields" {
  printf 'integration: cert-manager\ncapability: scheme-enforced\n' >> "$SCENARIO"
  validate
  printf 'capabilities: []\nconfigurations: []\n' >> "$SCENARIO"
  validate
  jq -e '.properties | .integration.deprecated and .capability.deprecated' "$SCHEMA"
}

@test "WS1 accepts multiple packs on both axes and no scenario-specific assertions" {
  cat > "$SCENARIO" <<'EOF'
id: customer-replica-secure-ingress
product: {chart: ./chart, release: app, namespace: app}
capabilities:
  - ref: certificates/cert-manager
  - ref: ingress-controllers/nginx
configurations:
  - ref: security-context/restricted
  - ref: network-policy/default-deny
  - ref: scheduling/node-selector
asserts: []
EOF
  validate
}

@test "either pack list can be used alone with explicit cluster and assertions" {
  for axis in capabilities configurations; do
    yq -i ".$axis = [{\"ref\": \"group/pack\"}]" "$SCENARIO"
    validate
    yq -i "del(.$axis)" "$SCENARIO"
  done
}

@test "empty lists cannot bypass the v1 cluster and assertion requirements" {
  printf 'capabilities: []\nconfigurations: []\n' >> "$SCENARIO"
  validate
  yq -i 'del(.cluster) | .asserts = []' "$SCENARIO"
  run validate
  [ "$status" -eq 1 ]
  jq -e 'any(.errors[]; .path == "$.asserts") and any(.errors[]; .message | contains("cluster"))' <<< "$output"
}

@test "pack lists reject scalars, malformed refs, traversal and extra fields" {
  validate
  for axis in capabilities configurations; do
    for invalid in 'group/name' '[group/name]' '[{}]' '[{ref: 1}]' '[{ref: ""}]' \
                   '[{ref: ../name}]' '[{ref: group/name, typo: true}]'; do
      echo "$axis: $invalid" >> "$SCENARIO"
      run validate
      [ "$status" -eq 1 ]
      jq -e --arg axis "$axis" 'any(.errors[]; .path | startswith("$." + $axis))' <<< "$output"
      yq -i "del(.$axis)" "$SCENARIO"
    done
  done
}

@test "unresolved packs stop run and standalone apply before cluster access" {
  export PROJECT_DIR="$BATS_TEST_TMPDIR" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export PATH="$PROJECT_DIR/bin:$PATH"
  mkdir -p "$PROJECT_DIR/bin"
  cat > "$PROJECT_DIR/bin/blocked" <<'EOF'
#!/bin/sh
touch "$PROJECT_DIR/called"
exit 1
EOF
  chmod +x "$PROJECT_DIR/bin/blocked"
  for tool in helm kubectl kind docker minikube; do
    ln -s blocked "$PROJECT_DIR/bin/$tool"
  done
  for axis in capabilities configurations; do
    echo "$axis: [{ref: group/unknown}]" >> "$SCENARIO"
    for script in run-scenario apply-scenario; do
      run bash "$SCRIPTS/$script.sh" "$SCENARIO"
      [ "$status" -eq 1 ]
      [[ "$output" == *"unresolved scenario pack"* ]]
      [ ! -e "$PROJECT_DIR/called" ]
    done
    yq -i "del(.$axis)" "$SCENARIO"
  done
}

# Layouts differ in where resolve_project_dir lands: PROJECT_DIR is the project
# (configured, flat) or its chart-test/ directory (unconfigured nested).
layout() {
  P="$BATS_TEST_TMPDIR/proj"
  local pack="$P/chart-test/packs/configurations/g/p"
  mkdir -p "$pack/fixtures"
  cat > "$pack/pack.yaml" <<'EOF2'
preinstall: []
intents: {}
min_depth: L3
enforcement: true
asserts:
  - {type: pods-ready, namespace: $product}
  - {type: smoke-script, path: fixtures/check.sh}
  - type: policy-denies-violation
    namespace: $product
    policy_name: restrict
    policy_type: kyverno
    violating_fixture: fixtures/bad.yaml
    compliant_fixture: fixtures/ok.yaml
EOF2
  printf '#!/bin/sh\nexit 0\n' > "$pack/fixtures/check.sh"
  chmod +x "$pack/fixtures/check.sh"
  echo '{}' | tee "$pack/fixtures/bad.yaml" > "$pack/fixtures/ok.yaml"
  case "$1" in
    configured) touch "$P/helm-testgrid-matrix.yaml"; SCEN="$P/chart-test/scenarios/g/x.yaml"; WANT="$P" ;;
    flat) SCEN="$P/chart-test/scenarios/x.yaml"; WANT="$P" ;;
    nested) SCEN="$P/chart-test/scenarios/g/x.yaml"; WANT="$P/chart-test" ;;
  esac
  mkdir -p "$(dirname "$SCEN")" "$WANT/chart"
  printf 'apiVersion: v2\nname: c\nversion: 0.1.0\n' > "$WANT/chart/Chart.yaml"
  cat > "$SCEN" <<'EOF2'
id: x
cluster: {provider: kind}
product: {chart: ./chart, release: app, namespace: app}
configurations: [{ref: g/p}]
asserts: [{type: pods-ready, namespace: app}]
EOF2
  # Succeeding stubs: apply-scenario.sh then runs to the end with no cluster.
  mkdir -p "$P/bin"
  for tool in helm kubectl kind docker; do
    printf '#!/bin/sh\nexit 0\n' > "$P/bin/$tool"
    chmod +x "$P/bin/$tool"
  done
  export PATH="$P/bin:$PATH" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  unset PROJECT_DIR CTS_REQUIRE_FRESH
}

@test "pack assertion paths resolve under the runner's PROJECT_DIR in every layout" {
  for l in configured flat nested; do
    rm -rf "$BATS_TEST_TMPDIR/proj"
    layout "$l"
    plan=$(ENGINE_DIR="$SCRIPTS/.." bash -c '. "$1/lib/scenario-packs.sh"; scenario_pack_plan "$2" "$3"' _ "$SCRIPTS" "$SCEN" "$WANT")
    n=0
    while read -r path; do
      [ -f "$WANT/$path" ] || { echo "$l: $WANT/$path missing"; return 1; }
      n=$((n + 1))
    done < <(jq -r '.scenario.asserts[] | .path, .violating_fixture, .compliant_fixture | select(. != null)' <<< "$plan")
    [ "$n" -eq 3 ]
    run bash "$SCRIPTS/apply-scenario.sh" "$SCEN"
    [ "$status" -eq 0 ]
    [[ "$output" == *"==> PROJECT_DIR=$WANT"$'\n'* ]]
  done
}

@test "a missing pack assertion file stops run and apply, naming the path" {
  layout nested
  cat > "$P/bin/uv" <<'EOF2'
#!/bin/sh
cat <<'JSON'
{"scenario": {"id": "x", "cluster": {"provider": "kind"},
 "product": {"chart": "./chart", "release": "app", "namespace": "app"},
 "asserts": [{"type": "smoke-script", "path": "chart-test/gone.sh"},
             {"type": "policy-denies-violation", "violating_fixture": "gone.yaml", "compliant_fixture": "ok.yaml"}]},
 "assertion_packs": ["configurations/g/p", "configurations/g/p"]}
JSON
EOF2
  chmod +x "$P/bin/uv"
  for script in run-scenario apply-scenario; do
    run bash "$SCRIPTS/$script.sh" "$SCEN"
    [ "$status" -eq 1 ]
    [[ "$output" == *"asserts[0].path not found: $WANT/chart-test/gone.sh"* ]]
    # The error is the last output: no later stage runs after the stop.
    [[ "${lines[-1]}" == "ERROR: asserts[0].path not found: "* ]]
    [[ "$output" != *"==> Scenario"* && "$output" != *"No cluster will be created"* ]]
  done
  # An existing first file does not hide a missing second one.
  touch "$WANT/chart-test/gone.sh" 2>/dev/null || { mkdir -p "$WANT/chart-test"; touch "$WANT/chart-test/gone.sh"; }
  run bash "$SCRIPTS/apply-scenario.sh" "$SCEN"
  [ "$status" -eq 1 ]
  [[ "$output" == *"asserts[1].violating_fixture not found: $WANT/gone.yaml"* ]]
  [[ "${lines[-1]}" == "ERROR: asserts[1].violating_fixture not found: "* ]]
}
