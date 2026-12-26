#!/usr/bin/env bats
# Real runner, replay and assertion dispatch. All cluster tools are stubs.

setup() {
  local bin="$BATS_TEST_TMPDIR/bin" scripts="$BATS_TEST_TMPDIR/scripts" tool
  export PROJECT_DIR="$BATS_TEST_TMPDIR/project" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export PATH="$bin:$PATH" CALLS="$BATS_TEST_TMPDIR/calls" KUBE_CONTEXT=kind-lifecycle
  export HELM_REPOSITORY_CONFIG="$BATS_TEST_TMPDIR/repositories.yaml"
  RUNNER="$scripts/run-scenario.sh"
  APPLY="$scripts/apply-scenario.sh"
  SCENARIO="$PROJECT_DIR/scenario.yaml"
  mkdir -p "$bin" "$scripts" "$PROJECT_DIR/chart" "$PROJECT_DIR/chart-test/asserts"
  cp -f "$BATS_TEST_DIRNAME/../"{run,apply}-scenario.sh "$scripts/"
  ln -s "$BATS_TEST_DIRNAME/../lib" "$scripts/lib"
  ln -s "$BATS_TEST_DIRNAME/../../asserts" "$BATS_TEST_TMPDIR/asserts"
  ln -s "$BATS_TEST_DIRNAME/../../templates" "$BATS_TEST_TMPDIR/templates"
  for tool in cluster-up cluster-down; do
    printf 'echo "%s" >> "$CALLS"\n' "$tool" > "$scripts/$tool.sh"
  done
  for tool in kind docker minikube; do
    printf '#!/bin/sh\nexit 1\n' > "$bin/$tool"
  done
  printf '#!/bin/sh\necho "$*" >> "$CALLS.kube"\n' > "$bin/kubectl"
  cat > "$bin/helm" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  template) echo "$*" > "$CALLS.render"; exit 0 ;;
  version) exit 0 ;;
  show) echo '{}'; exit 0 ;;
esac
[[ "$1 $2" == "--kube-context kind-lifecycle" ]] || exit 95
shift 2
[[ "$1" != list ]] || exit 0
echo "$*" >> "$CALLS"
case "$1" in
  get)
    [[ "$*" == "get manifest demo --namespace shop" ]] || exit 96
    [[ "${MANIFEST:-}" != missing ]] || exit 1
    if [[ $(grep -c '^get ' "$CALLS") == 2 ]]; then
      case ${MANIFEST:-} in
        changed) echo synthetic-changed; exit 0 ;;
        error) echo synthetic-original; exit 1 ;;
        empty) exit 0 ;;
      esac
    fi
    echo synthetic-original ;;
  install|upgrade|rollback)
    if [[ "${FAIL_HELM:-}" == reapply && "$1" == upgrade && $(grep -c '^upgrade ' "$CALLS") == 2 ]]; then exit 1; fi
    [[ "$1" != "${FAIL_HELM:-}" ]] || exit 1 ;;
  *) exit 97 ;;
esac
EOF
  cat > "$PROJECT_DIR/chart-test/asserts/probe.sh" <<'EOF'
echo "assert $ASSERT_NAME $RELEASE $NAMESPACE" >> "$CALLS"
n=$(grep -c '^assert ' "$CALLS")
echo "check $n"
if [[ "$n" == "${FAIL_CHECK:-}" ]]; then echo "ASSERTION_RESULT: FAIL"; fi
EOF
  chmod +x "$bin/"* "$PROJECT_DIR/chart-test/asserts/probe.sh"
  echo 'replicas: 1' > "$PROJECT_DIR/base values.yaml"
  cat > "$SCENARIO" <<'EOF'
id: lifecycle
cluster: {provider: kind, helm_timeout: 7m}
product: {chart: ./chart, release: demo, namespace: shop, values: base values.yaml, set: {replicas: 2}}
lifecycle:
  upgrade_from: {chart: oci://example.test/app, version: 1.2.0}
  idempotency: true
  rollback: true
asserts: [{type: probe, name: ready}]
EOF
}

@test "lifecycle schema and direct callers reject malformed or unpaired steps before cluster access" {
  command -v check-jsonschema >/dev/null || skip "requires check-jsonschema"
  local schema="$BATS_TEST_TMPDIR/templates/scenario.schema.json" value script
  check-jsonschema --schemafile "$schema" "$SCENARIO"
  for value in 'null' '{"upgrade_from":{"chart":"app"}}' '{"upgrade_from":{"chart":"--help","version":"1"}}' \
      '{"upgrade_from":{"chart":"app","version":1}}' '{"rollback":true}' '{"rollback":"false"}' \
      '{"idempotency":null}' '{"idempotent":true}'; do
    VALUE="$value" yq -i '.lifecycle = (strenv(VALUE) | from_json)' "$SCENARIO"
    run check-jsonschema --schemafile "$schema" "$SCENARIO"
    [ "$status" -eq 1 ]
    for script in "$RUNNER" "$APPLY"; do
      run bash "$script" "$SCENARIO"
      [ "$status" -ne 0 ]
      [[ "$output" == *"ERROR: invalid lifecycle"* ]]
      [ ! -e "$CALLS" ]
      [ ! -e "$CALLS.kube" ]
    done
  done
}

@test "a local baseline with the wrong version cannot touch the cluster" {
  mkdir "$PROJECT_DIR/old"
  echo 'version: 1.2.1' > "$PROJECT_DIR/old/Chart.yaml"
  yq -i '.lifecycle.upgrade_from.chart = "./old"' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -ne 0 ]
  [[ "$output" == *"lifecycle.upgrade_from.version"* ]]
  [ ! -e "$CALLS" ]
  [ ! -e "$CALLS.kube" ]
}

@test "upgrade, identical reapply and revision-one rollback each run and preserve assertions" {
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  local target report
  target="upgrade demo $PROJECT_DIR/./chart --namespace shop --wait --timeout 7m -f $PROJECT_DIR/base values.yaml --set-json replicas=2"
  grep -F -- ' --is-upgrade ' "$CALLS.render"
  diff -u - "$CALLS" <<EOF
cluster-up
install demo oci://example.test/app --version 1.2.0 --namespace shop --wait --timeout 7m
$target
assert ready demo shop
get manifest demo --namespace shop
$target
get manifest demo --namespace shop
assert ready demo shop
rollback demo 1 --namespace shop --wait --timeout 7m
assert ready demo shop
EOF
  report=$(find "$REPORTS_DIR" -name result.yaml)
  yq -o=json '.' "$report" | jq -e '.status == "PASS" and
    [.asserts[].status] == ["PASS","PASS","PASS"] and
    (.asserts[2].notes | contains("rollback"))'
  local logs="${report%/*}/artifacts/logs"
  grep -Fx 'check 1' "$logs/assert-0-ready.log"
  grep -Fx 'check 2' "$logs/idempotency-assert-0-ready.log"
  grep -Fx 'check 3' "$logs/rollback-assert-0-ready.log"
}

@test "standalone idempotency checks the same release without installing a baseline" {
  yq -i '.lifecycle = {"idempotency":true, "rollback":false}' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  [ "$(cut -d' ' -f1 "$CALLS")" = $'cluster-up\nupgrade\nassert\nget\nupgrade\nget\nassert' ]
  grep -F 'upgrade --install demo ' "$CALLS"
  grep -F 'upgrade demo ' "$CALLS"
  run grep -F -- ' --is-upgrade ' "$CALLS.render"
  [ "$status" -eq 1 ]
}

@test "a failed upgrade assertion prevents both reapply and rollback" {
  export FAIL_CHECK=1
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [ "$(cut -d' ' -f1 "$CALLS")" = $'cluster-up\ninstall\nupgrade\nassert' ]
  yq -e '.status == "FAIL" and .asserts[0].status == "FAIL"' "$REPORTS_DIR"/*/result.yaml
}

@test "a rollback assertion can fail the scenario without erasing the upgrade result" {
  export FAIL_CHECK=2
  yq -i 'del(.lifecycle.idempotency)' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [ "$(cut -d' ' -f1 "$CALLS")" = $'cluster-up\ninstall\nupgrade\nassert\nrollback\nassert' ]
  yq -e '.status == "FAIL" and .asserts[0].status == "PASS" and .asserts[1].status == "FAIL"' "$REPORTS_DIR"/*/result.yaml
}

@test "a failed post-reapply assertion blocks rollback" {
  export FAIL_CHECK=2
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [ "$(cut -d' ' -f1 "$CALLS")" = $'cluster-up\ninstall\nupgrade\nassert\nget\nupgrade\nget\nassert' ]
  yq -e '.status == "FAIL" and .asserts[1].status == "FAIL"' "$REPORTS_DIR"/*/result.yaml
}

@test "changed, unreadable or empty release manifests fail closed without leaking the diff" {
  local mode
  for mode in changed error empty missing; do
    export REPORTS_DIR="$BATS_TEST_TMPDIR/$mode" MANIFEST="$mode"
    : > "$CALLS"
    run bash "$RUNNER" "$SCENARIO"
    [ "$status" -eq 1 ]
    [[ "$output" != *synthetic-* ]]
    yq -e '.status == "FAIL" and .fail_stage == "idempotency"' "$REPORTS_DIR"/*/result.yaml
    [ "$(tail -1 "$CALLS")" = cluster-down ]
    [ "$(grep -c '^assert ' "$CALLS")" = 1 ]
    if [[ "$mode" == missing ]]; then
      [ "$(grep -c '^upgrade ' "$CALLS")" = 1 ]
    fi
    run grep -r 'synthetic-' "$REPORTS_DIR"
    [ "$status" -eq 1 ]
  done
}

@test "Helm lifecycle errors record the failed step and stop subsequent checks" {
  local step stage
  for step in install upgrade reapply rollback; do
    export REPORTS_DIR="$BATS_TEST_TMPDIR/$step" FAIL_HELM="$step"
    : > "$CALLS"
    run bash "$RUNNER" "$SCENARIO"
    [ "$status" -eq 1 ]
    stage="$step"
    [ "$step" != install ] || stage=upgrade-from
    if [[ "$step" == reapply ]]; then
      stage=idempotency
      step=upgrade
    fi
    [ "$(yq '.fail_stage' "$REPORTS_DIR"/*/result.yaml)" = "$stage" ]
    [ "$(tail -2 "$CALLS" | cut -d' ' -f1)" = "$step"$'\ncluster-down' ]
  done
}

@test "replay uses the bundled local source chart and never rolls back without assertions" {
  mkdir "$PROJECT_DIR/old"
  echo 'version: 1.2.0' > "$PROJECT_DIR/old/Chart.yaml"
  yq -i '.lifecycle.upgrade_from.chart = "./old"' "$SCENARIO"
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  grep -F "install demo $PROJECT_DIR/./old --version 1.2.0" "$CALLS"
  local bundle
  bundle=$(find "$REPORTS_DIR" -name artifacts -type d)
  : > "$CALLS"
  run env PROJECT_DIR="$bundle" bash "$APPLY" "$bundle/scenario.yaml"
  [ "$status" -eq 0 ]
  [[ "$output" == *rollback*run-scenario.sh* ]]
  grep -F "install demo $bundle/./upgrade-from --version 1.2.0" "$CALLS"
  [ "$(cut -d' ' -f1 "$CALLS")" = $'install\nupgrade\nget\nupgrade\nget' ]
}
