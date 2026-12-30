#!/usr/bin/env bats
# dispatch-verdict.bats — dispatch-swarm.sh --run must fail closed:
#   (a) no per-scenario result.yaml is FAIL, never PASS from an exit code
#   (b) INTERRUPTED is counted in fail:, not skip:
#   (c) gke/eks/aks scenarios (CTS_INCLUDE_CLOUD_NATIVE=1) are recorded
#       AUTHORED, run-level and per scenario, without executing
#       run-scenario.sh or composing a cluster; aggregate.sh then passes them
#       as AUTHORED. AUTHORED from an executed (non-cloud) scenario fails.
#   (d) SIGTERM mid-run writes a parseable run-level result.yaml with the
#       in-flight scenario as INTERRUPTED, atomically (no tmp file left)
#
# Hermetic: same stub harness as dispatch-cleanup-scoping.bats (fake kind on
# PATH, stub run-scenario.sh / cluster-down.sh). No real clusters.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ENGINE_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"

  WORK_DIR="$(mktemp -d)"
  export DISPATCH_TEST_STATE="$WORK_DIR/state"
  mkdir -p "$DISPATCH_TEST_STATE"

  # dispatch-swarm.sh requires bash >= 4
  BASH_CMD="$(command -v bash)"
  if [ -x /opt/homebrew/bin/bash ]; then
    BASH_CMD=/opt/homebrew/bin/bash
  fi
}

teardown() {
  rm -rf "$WORK_DIR" 2>/dev/null || true
}

_has_modern_bash() {
  "$BASH_CMD" -c '[ "${BASH_VERSINFO[0]:-0}" -ge 4 ]'
}

# ---------------------------------------------------------------------------
# Stubs (copied from dispatch-cleanup-scoping.bats)
# ---------------------------------------------------------------------------

_setup_fake_kind() {
  FAKE_BIN="$WORK_DIR/bin"
  mkdir -p "$FAKE_BIN"
  export KIND_STATE="$DISPATCH_TEST_STATE/kind-clusters"
  export KIND_DELETIONS="$DISPATCH_TEST_STATE/kind-deletions.log"
  printf 'helm-testgrid-matrix-default\n' > "$KIND_STATE"
  : > "$KIND_DELETIONS"

  cat > "$FAKE_BIN/kind" <<'KINDEOF'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  get)
    cat "$KIND_STATE"
    ;;
  delete)
    name=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "--name" ] && [ $# -ge 2 ]; then name="$2"; shift; fi
      shift
    done
    if [ -n "$name" ]; then
      echo "$name" >> "$KIND_DELETIONS"
      grep -vx "$name" "$KIND_STATE" > "$KIND_STATE.tmp" || true
      mv "$KIND_STATE.tmp" "$KIND_STATE"
    fi
    ;;
esac
exit 0
KINDEOF
  chmod +x "$FAKE_BIN/kind"
}

_setup_fake_scripts() {
  FAKE_SCRIPTS="$WORK_DIR/scripts"
  mkdir -p "$FAKE_SCRIPTS/lib"

  cp "$SCRIPTS_DIR/dispatch-swarm.sh" "$FAKE_SCRIPTS/"

  for f in "$SCRIPTS_DIR/lib/"*; do
    [ -e "$f" ] || continue
    ln -sf "$f" "$FAKE_SCRIPTS/lib/$(basename "$f")"
  done
  ln -sfn "$ENGINE_DIR/defaults" "$WORK_DIR/defaults"

  cat > "$FAKE_SCRIPTS/cluster-down.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$FAKE_SCRIPTS/cluster-down.sh"

  mkdir -p "$WORK_DIR/templates"
  ln -sf "$ENGINE_DIR/templates/agent-brief.md.tmpl" \
         "$WORK_DIR/templates/agent-brief.md.tmpl"
}

# Stub run-scenario.sh, parameterized by env toggles:
#   CTS_TEST_NO_RESULT=1          exit 0 WITHOUT writing a scenario result dir
#   CTS_TEST_WRITE_STATUS=<S>     write result.yaml with status: <S> (default PASS)
#   CTS_TEST_SEND_TERM=1          SIGTERM the dispatch process on the FIRST call
_setup_stub_run_scenario() {
  cat > "$FAKE_SCRIPTS/run-scenario.sh" <<'STUBEOF'
#!/usr/bin/env bash
set -euo pipefail

SCENARIO_FILE="${1:?scenario file required}"
SCENARIO_ID=$(grep '^id:' "$SCENARIO_FILE" | head -1 | sed 's/^id:[[:space:]]*//')

echo "${CLUSTER_NAME:?CLUSTER_NAME must be set}" >> "$KIND_STATE"

CALL_COUNTER_FILE="${DISPATCH_TEST_STATE}/call_count"
if [ -f "$CALL_COUNTER_FILE" ]; then
  CALL_NUM=$(( $(cat "$CALL_COUNTER_FILE") + 1 ))
else
  CALL_NUM=1
fi
echo "$CALL_NUM" > "$CALL_COUNTER_FILE"

if [ "${CTS_TEST_NO_RESULT:-0}" != "1" ]; then
  # Same shape as run-scenario.sh: scenario-<id>-<date>-<time>[-<n>]; an optional
  # $DISPATCH_TEST_STATE/suffix-<id> file supplies the collision suffix.
  RESULT_DIR="${REPORTS_DIR}/scenario-${SCENARIO_ID}-$(date +%Y%m%d-%H%M%S)$(cat "${DISPATCH_TEST_STATE}/suffix-${SCENARIO_ID}" 2>/dev/null || true)"
  mkdir -p "$RESULT_DIR"
  cat > "$RESULT_DIR/result.yaml" <<YAML
run_id: fake
scenario_id: ${SCENARIO_ID}
status: $(cat "${DISPATCH_TEST_STATE}/status-${SCENARIO_ID}" 2>/dev/null || echo "${CTS_TEST_WRITE_STATUS:-PASS}")
fail_stage: ""
fail_msg: ""
asserts: []
YAML
fi

if [ "${CTS_TEST_SEND_TERM:-0}" = "1" ] && [ "$CALL_NUM" -eq 1 ]; then
  kill -TERM "$PPID" 2>/dev/null || true
fi

exit 0
STUBEOF
  chmod +x "$FAKE_SCRIPTS/run-scenario.sh"
}

_write_fake_scenario() { # $1 = file stem, $2 = scenario id, $3 = provider
  cat > "$FAKE_PROJECT/chart-test/scenarios/$1.yaml" <<YAML
id: $2
name: "Fake scenario $2"
cluster:
  provider: $3
  k8s_version: v1.36.1
product:
  chart: chart
  release: fake
  namespace: fake
asserts:
  - type: pods-ready
    namespace: fake
    timeout: 1m
tags: [test]
mechanisms: [addon:none]
YAML
}

_setup_fake_project() {
  local n="${1:-1}"
  FAKE_PROJECT="$WORK_DIR/project"
  mkdir -p "$FAKE_PROJECT/chart-test/scenarios"
  mkdir -p "$FAKE_PROJECT/chart"

  cat > "$FAKE_PROJECT/chart/Chart.yaml" <<YAML
apiVersion: v2
name: fake-chart
version: 0.1.0
YAML

  cat > "$FAKE_PROJECT/helm-testgrid-matrix.yaml" <<YAML
schema_version: 1
project:
  name: fake
scenarios_dir: chart-test/scenarios
suites:
  test-suite:
    tag_filter: [test]
YAML

  for i in $(seq 1 "$n"); do
    _write_fake_scenario "fake-$i" "fake-scenario-$i" kind
  done
}

_run_dispatch() {
  local run_id="$1"
  export REPORTS_DIR="$WORK_DIR/reports"
  mkdir -p "$REPORTS_DIR"
  RUN_DIR="$REPORTS_DIR/$run_id"
  run env PATH="$FAKE_BIN:$PATH" "$BASH_CMD" \
    "$FAKE_SCRIPTS/dispatch-swarm.sh" "$FAKE_PROJECT" test-suite 1 "$run_id" --run
}

_setup_all() {
  _has_modern_bash || skip "bash >= 4 required"
  _setup_fake_kind
  _setup_fake_scripts
  _setup_stub_run_scenario
  _setup_fake_project "${1:-1}"
}

# ---------------------------------------------------------------------------
# (a) no evidence is FAIL, never PASS
# ---------------------------------------------------------------------------

@test "no scenario result.yaml + exit 0 is recorded FAIL, not PASS" {
  _setup_all 1

  export CTS_TEST_NO_RESULT=1
  _run_dispatch "run-verdict-noresult"
  unset CTS_TEST_NO_RESULT

  # The exit-code gate belongs to aggregate.sh; dispatch itself still exits 0.
  [ "$status" -eq 0 ]
  [ "$(yq '.scenarios[0].id' "$RUN_DIR/result.yaml")" = "fake-scenario-1" ]
  [ "$(yq '.scenarios[0].status' "$RUN_DIR/result.yaml")" = "FAIL" ]
  [ "$(yq '.fail' "$RUN_DIR/result.yaml")" = "1" ]
  [ "$(yq '.pass' "$RUN_DIR/result.yaml")" = "0" ]
  echo "$output" | grep -q "no result.yaml found for scenario 'fake-scenario-1'"
}

# ---------------------------------------------------------------------------
# (b) INTERRUPTED is failing
# ---------------------------------------------------------------------------

@test "scenario result status INTERRUPTED counts in fail:, not skip:" {
  _setup_all 1

  export CTS_TEST_WRITE_STATUS=INTERRUPTED
  _run_dispatch "run-verdict-interrupted"
  unset CTS_TEST_WRITE_STATUS

  [ "$status" -eq 0 ]
  [ "$(yq '.scenarios[0].status' "$RUN_DIR/result.yaml")" = "INTERRUPTED" ]
  [ "$(yq '.fail' "$RUN_DIR/result.yaml")" = "1" ]
  [ "$(yq '.skip' "$RUN_DIR/result.yaml")" = "0" ]
  [ "$(yq '.pass' "$RUN_DIR/result.yaml")" = "0" ]
}

# ---------------------------------------------------------------------------
# result dir lookup matches the exact scenario-<id>-<ts>[-<n>] shape
# ---------------------------------------------------------------------------

_setup_prefixed_pair() {
  _setup_all 1
  rm -f "$FAKE_PROJECT/chart-test/scenarios/"*.yaml
  # a-extra runs first, so its dir already exists, sorting after labels-on's, when labels-on is looked up
  _write_fake_scenario a-extra labels-on-extra kind
  _write_fake_scenario b-on labels-on kind
  echo FAIL > "$DISPATCH_TEST_STATE/status-labels-on-extra"
  echo PASS > "$DISPATCH_TEST_STATE/status-labels-on"
}

@test "result lookup for id X ignores sibling dir of id X-extra that sorts later" {
  _setup_prefixed_pair

  _run_dispatch "run-verdict-sibling"

  [ "$status" -eq 0 ]
  [ "$(yq '.scenarios[] | select(.id == "labels-on") | .status' "$RUN_DIR/result.yaml")" = "PASS" ]
  [ "$(yq '.scenarios[] | select(.id == "labels-on-extra") | .status' "$RUN_DIR/result.yaml")" = "FAIL" ]
}

@test "result dir with a -<n> collision suffix is accepted for its own id" {
  _setup_prefixed_pair
  echo -2 > "$DISPATCH_TEST_STATE/suffix-labels-on"

  _run_dispatch "run-verdict-suffix"

  [ "$status" -eq 0 ]
  [ "$(yq '.scenarios[] | select(.id == "labels-on") | .status' "$RUN_DIR/result.yaml")" = "PASS" ]
  ! echo "$output" | grep -q "no result.yaml found"
}

# ---------------------------------------------------------------------------
# (c) cloud-provider scenarios are AUTHORED, never executed
# ---------------------------------------------------------------------------

@test "CTS_INCLUDE_CLOUD_NATIVE=1: gke scenario is AUTHORED, not executed, no cluster composed" {
  _setup_all 1
  # Sorts before fake-1.yaml, so it takes run index 1; the kind scenario is 2.
  _write_fake_scenario "fake-0-gke" "fake-gke" gke

  export CTS_INCLUDE_CLOUD_NATIVE=1
  _run_dispatch "run-verdict-cloud"
  unset CTS_INCLUDE_CLOUD_NATIVE

  [ "$status" -eq 0 ]

  # Only the kind scenario reached run-scenario.sh
  [ "$(cat "$DISPATCH_TEST_STATE/call_count")" = "1" ]
  [ "$(echo "$output" | grep -c 'Running: fake-gke')" -eq 0 ]

  [ "$(yq '.scenarios[] | select(.id == "fake-gke") | .status' "$RUN_DIR/result.yaml")" = "AUTHORED" ]
  [ "$(yq '.scenarios[] | select(.id == "fake-scenario-1") | .status' "$RUN_DIR/result.yaml")" = "PASS" ]
  [ "$(yq '.skip' "$RUN_DIR/result.yaml")" = "1" ]
  [ "$(yq '.pass' "$RUN_DIR/result.yaml")" = "1" ]
  [ "$(yq '.fail' "$RUN_DIR/result.yaml")" = "0" ]
  echo "$output" | grep -q "fake-gke: provider 'gke' is authored-only"

  # No cluster name composed for the gke scenario: the only deletion is the
  # kind scenario's index-2 cluster.
  [ "$(grep -c . "$KIND_DELETIONS")" -eq 1 ]
  grep -qx 'helm-testgrid-matrix-verdict-cloud-2' "$KIND_DELETIONS"
  [ "$(grep -c -- '-1$' "$KIND_DELETIONS")" -eq 0 ]

  # Per-scenario evidence where aggregate.sh looks, written atomically.
  authored=$(find "$RUN_DIR" -path "$RUN_DIR/scenario-fake-gke-*/result.yaml")
  [ "$(printf '%s\n' "$authored" | grep -c .)" -eq 1 ]
  [ "$(yq '.scenario_id' "$authored")" = "fake-gke" ]
  [ "$(yq '.status' "$authored")" = "AUTHORED" ]
  [ "$(yq '.fail_msg' "$authored")" = "authored-only provider gke; not executed" ]
  [ "$(find "$RUN_DIR" -name 'result.yaml.tmp.*' | wc -l | tr -d ' ')" -eq 0 ]
}

@test "AUTHORED scenario dir name carries the UTC time, whatever TZ is set" {
  _setup_all 1
  _write_fake_scenario "fake-0-gke" "fake-gke" gke
  local before after stamp
  before="$(date -u +%Y%m%d-%H)"
  CTS_INCLUDE_CLOUD_NATIVE=1 TZ=Etc/GMT-14 _run_dispatch "run-verdict-utc"
  after="$(date -u +%Y%m%d-%H)"
  [ "$status" -eq 0 ]
  stamp="$(basename "$(find "$RUN_DIR" -maxdepth 1 -type d -name 'scenario-fake-gke-*')")"
  stamp="${stamp#scenario-fake-gke-}"
  [[ "$stamp" == "$before"* || "$stamp" == "$after"* ]]
}

@test "cloud AUTHORED + kind PASS run aggregates green; AUTHORED is never counted as PASS" {
  _setup_all 1
  _write_fake_scenario "fake-0-gke" "fake-gke" gke

  export CTS_INCLUDE_CLOUD_NATIVE=1
  _run_dispatch "run-verdict-cloud-agg"
  unset CTS_INCLUDE_CLOUD_NATIVE
  [ "$status" -eq 0 ]

  REPORTS_DIR="$REPORTS_DIR" run bash "$SCRIPTS_DIR/aggregate.sh" "run-verdict-cloud-agg"
  echo "exit=$status" >&2
  echo "output=$output" >&2
  [ "$status" -eq 0 ]

  rows=$(python3 -c "
import csv
with open('$RUN_DIR/scenario-matrix.csv', newline='') as f:
    print(' '.join(sorted(r['scenario_id'] + '=' + r['status'] for r in csv.DictReader(f))))
")
  echo "rows=$rows" >&2
  [ "$rows" = "fake-gke=AUTHORED fake-scenario-1=PASS" ]
  grep -qx -- '- AUTHORED: 1' "$RUN_DIR/lessons-learned.md"
  grep -qx -- '- PASS: 1' "$RUN_DIR/lessons-learned.md"
}

@test "AUTHORED from an executed (kind) scenario's result.yaml counts in fail:" {
  _setup_all 1

  export CTS_TEST_WRITE_STATUS=AUTHORED
  _run_dispatch "run-verdict-fake-authored"
  unset CTS_TEST_WRITE_STATUS

  [ "$status" -eq 0 ]
  [ "$(yq '.scenarios[0].status' "$RUN_DIR/result.yaml")" = "AUTHORED" ]
  [ "$(yq '.fail' "$RUN_DIR/result.yaml")" = "1" ]
  [ "$(yq '.skip' "$RUN_DIR/result.yaml")" = "0" ]
}

# ---------------------------------------------------------------------------
# (d) SIGTERM: the trap writes the truth, atomically
# ---------------------------------------------------------------------------

@test "SIGTERM mid-run: run-level result.yaml records the in-flight scenario as INTERRUPTED" {
  _setup_all 2

  export CTS_TEST_SEND_TERM=1
  _run_dispatch "run-verdict-sigterm"
  unset CTS_TEST_SEND_TERM

  [ "$status" -ne 0 ]
  [ "$(cat "$DISPATCH_TEST_STATE/call_count")" = "1" ]

  yq '.' "$RUN_DIR/result.yaml" >/dev/null
  [ "$(yq '.scenarios[] | select(.id == "fake-scenario-1") | .status' "$RUN_DIR/result.yaml")" = "INTERRUPTED" ]
  [ "$(yq '.fail' "$RUN_DIR/result.yaml")" = "1" ]
  [ "$(yq '.pass' "$RUN_DIR/result.yaml")" = "0" ]
  [ "$(find "$RUN_DIR" -maxdepth 1 -name 'result.yaml.tmp.*' | wc -l | tr -d ' ')" -eq 0 ]
}
