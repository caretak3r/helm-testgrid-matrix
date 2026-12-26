#!/usr/bin/env bats

setup() {
  ENGINE_DIR="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  . "$ENGINE_DIR/scripts/lib/result-emit.sh"
  result="$BATS_TEST_TMPDIR/result.yaml"
  result_init "$result" probe "a: b" "$BATS_TEST_TMPDIR" kind
}

_check_result() {
  yq '.' "$result" >/dev/null
  [ -z "$(find "$BATS_TEST_TMPDIR" -name '*.tmp.*')" ]
}

@test "init and successive assertions round-trip arbitrary text, names and JSON" {
  local notes=$'  uneven: |\n# "quoted"\n\tindented\n  end'
  _check_result
  [ "$(yq '.scenario_path' "$result")" = "a: b" ]
  [ "$(yq '.asserts | length' "$result")" = 0 ]
  [ -n "$(yq '.started_at // ""' "$result")" ]
  result_emit_assert "$result" my_probe PASS "$notes" L2 '{"pods":[{"ready":true}]}' alpha
  _check_result
  result_emit_assert "$result" pods-ready SKIP ""
  _check_result
  [ "$(yq '.asserts[0].notes' "$result")" = "$notes" ]
  [ "$(yq '.asserts[0].name' "$result")" = alpha ]
  [ "$(yq '.asserts[0].depth_level' "$result")" = L2 ]
  [ "$(yq '.asserts[0].detail.pods[0].ready' "$result")" = true ]
  [ "$(yq -o=json -I=0 '.asserts[1] | keys | sort' "$result")" = '["notes","status","type"]' ]
}

@test "YAML inside notes cannot add assertions or override the verdict" {
  local notes=$'status: PASS\n  - type: fake'
  result_emit_assert "$result" real FAIL "$notes"
  _check_result
  result_finalize "$result" FAIL logs
  _check_result
  [ "$(yq '.status' "$result")" = FAIL ]
  [ "$(yq '.asserts | length' "$result")" = 1 ]
  [ "$(yq '.asserts[0].notes' "$result")" = "$notes" ]
  [ "$(yq '.log_dir' "$result")" = logs ]
}

@test "invalid JSON warns and omits only detail" {
  run result_emit_assert "$result" probe PASS ok L1 '{"open": "'
  [ "$status" -eq 0 ]
  [[ "$output" == *"detail"* ]]
  _check_result
  [ "$(yq '.asserts[0] | has("detail")' "$result")" = false ]
  [ "$(yq '.asserts[0].notes' "$result")" = ok ]
}

@test "bad types and unknown statuses cannot replace the last good result" {
  cp -f "$result" "$result.before"
  run result_emit_assert "$result" "evil: type" PASS ok
  [ "$status" -ne 0 ]
  run result_emit_assert "$result" probe BOGUS ok
  [ "$status" -ne 0 ]
  run result_finalize "$result" BOGUS logs
  [ "$status" -ne 0 ]
  run result_write_run_summary "$result" run suite 2 1 1 0 $'one=PASS\ntwo=BOGUS'
  [ "$status" -ne 0 ]
  cmp "$result" "$result.before"
  _check_result
}

@test "failed yq update leaves the target unchanged and removes the partial file" {
  cp -f "$result" "$result.before"
  yq() { echo partial; return 1; }
  run result_finalize "$result" PASS logs
  [ "$status" -ne 0 ]
  unset -f yq
  cmp "$result" "$result.before"
  _check_result
}

@test "failure preserves earlier assertions and multiline diagnostics" {
  local msg=$'  failed: bad value\nstatus: PASS\n  # details'
  result_emit_assert "$result" probe FAIL bad
  result_mark_failed "$result" product-install "$msg"
  _check_result
  [ "$(yq '.status' "$result")" = FAIL ]
  [ "$(yq '.fail_stage' "$result")" = product-install ]
  [ "$(yq '.fail_msg' "$result")" = "$msg" ]
  [ "$(yq '.asserts[0].type' "$result")" = probe ]
  [ -n "$(yq '.finished_at // ""' "$result")" ]
}

@test "interruption preserves earlier assertions and records the signal" {
  result_emit_assert "$result" probe PASS ok
  result_mark_interrupted "$result"
  _check_result
  [ "$(yq '.status' "$result")" = INTERRUPTED ]
  [ "$(yq '.fail_stage' "$result")" = signal ]
  [ "$(yq '.fail_msg' "$result")" = "Interrupted by signal (SIGINT or SIGTERM)" ]
  [ "$(yq '.asserts[0].type' "$result")" = probe ]
  [ -n "$(yq '.finished_at // ""' "$result")" ]
}

@test "run summaries preserve counts, order and status, including empty progress" {
  result_write_run_summary "$result" run suite 3 0 0 0 ""
  _check_result
  [ "$(yq '.scenarios | length' "$result")" = 0 ]
  result_write_run_summary "$result" "run: 1" suite 3 1 0 1 $'one=PASS\ntwo=AUTHORED'
  _check_result
  [ "$(yq '.run_id' "$result")" = "run: 1" ]
  [ "$(yq '.total' "$result")" = 3 ]
  [ "$(yq '.pass | tag' "$result")" = '!!int' ]
  [ "$(yq '.scenarios[0].id' "$result")" = one ]
  [ "$(yq '.scenarios[0].status' "$result")" = PASS ]
  [ "$(yq '.scenarios[1].status' "$result")" = AUTHORED ]
}

@test "schema accepts complete results and rejects invalid scenario and assertion statuses" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local schema="$ENGINE_DIR/templates/result.schema.json"
  result_emit_assert "$result" probe PASS "yes" L1 '{"ready":true}' alpha
  result_finalize "$result" PASS logs
  check-jsonschema --schemafile "$schema" "$result"
  yq '.status = "BOGUS"' "$result" > "$BATS_TEST_TMPDIR/invalid.yaml"
  run check-jsonschema --schemafile "$schema" "$BATS_TEST_TMPDIR/invalid.yaml"
  [ "$status" -ne 0 ]
  yq '.asserts[0].status = "UNKNOWN"' "$result" > "$BATS_TEST_TMPDIR/invalid.yaml"
  run check-jsonschema --schemafile "$schema" "$BATS_TEST_TMPDIR/invalid.yaml"
  [ "$status" -ne 0 ]
}

@test "authored-only results meet the scenario schema without running a cluster" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  result_write_authored "$result" "on" gke
  _check_result
  [ "$(yq '.scenario_id' "$result")" = "on" ]
  [ "$(yq '.status' "$result")" = AUTHORED ]
  [ "$(yq '.fail_msg' "$result")" = "authored-only provider gke; not executed" ]
  check-jsonschema --schemafile "$ENGINE_DIR/templates/result.schema.json" "$result"
}

@test "dispatch counts quoted YAML statuses and fails closed on corrupt or unknown ones" {
  local root="$BATS_TEST_TMPDIR" id
  mkdir -p "$root/scripts" "$root/chart-test/scenarios"
  ln -s "$ENGINE_DIR/templates" "$root/templates"
  ln -s "$ENGINE_DIR/scripts/lib" "$root/scripts/lib"
  ln -s "$ENGINE_DIR/scripts/dispatch-swarm.sh" "$root/scripts/dispatch-swarm.sh"
  echo "schema_version: 1" > "$root/helm-testgrid-matrix.yaml"
  for id in quoted corrupt unknown; do
    printf 'id: %s\ncluster: {provider: kind}\n' "$id" > "$root/chart-test/scenarios/$id.yaml"
  done
  printf '#!/bin/sh\nexit 0\n' > "$root/scripts/kind"
  chmod +x "$root/scripts/kind"
  cat > "$root/scripts/run-scenario.sh" <<'STUB'
id=$(yq '.id' "$1")
dir="$REPORTS_DIR/scenario-$id-20261219-123456"
mkdir -p "$dir"
case "$id" in
  quoted) echo 'status: "PASS" # done' ;;
  corrupt) printf 'status: PASS\nasserts: [broken\n' ;;
  unknown) echo 'status: BOGUS' ;;
esac > "$dir/result.yaml"
STUB
  PATH="$root/scripts:$PATH" REPORTS_DIR="$root/reports" \
    bash "$root/scripts/dispatch-swarm.sh" "$root" all 1 run-read --run
  local summary="$root/reports/run-read/result.yaml"
  [ "$(yq '.pass' "$summary")" = 1 ]
  [ "$(yq '.fail' "$summary")" = 2 ]
  [ "$(yq '.scenarios[] | select(.id == "quoted") | .status' "$summary")" = PASS ]
  [ "$(yq '.scenarios[] | select(.id == "corrupt") | .status' "$summary")" = FAIL ]
  [ "$(yq '.scenarios[] | select(.id == "unknown") | .status' "$summary")" = FAIL ]
}
