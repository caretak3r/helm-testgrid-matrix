#!/usr/bin/env bats
# run-scenario-assert-results.bats — characterization of how
# engine/scripts/run-scenario.sh turns assert logs into result.yaml
# (last anchored ASSERTION_RESULT wins, exit-code fallback, PASS/FAIL/SKIP
# aggregation) and how it reacts to SIGINT.
#
# Hermetic: the REAL run-scenario.sh runs from a temp engine dir with stub
# kubectl/helm/kind on PATH and recording stubs for cluster-up.sh,
# apply-scenario.sh and cluster-down.sh. No cluster, no network.

# ---- harness (copied from run-scenario-terminal-states.bats) ----

setup() {
  command -v yq >/dev/null || skip "yq required"

  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ENGINE_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"

  WORK_DIR="$BATS_TEST_TMPDIR"
  export RS_TEST_STATE="$WORK_DIR/state"
  mkdir -p "$RS_TEST_STATE"
  echo "original-context" > "$RS_TEST_STATE/kube-context"
  : > "$RS_TEST_STATE/calls.log"

  BASH_CMD="$(command -v bash)"
  if [ -x /opt/homebrew/bin/bash ]; then
    BASH_CMD=/opt/homebrew/bin/bash
  fi

  _setup_fake_bin
  _setup_fake_engine
  _setup_fake_project
}

_has_modern_bash() {
  "$BASH_CMD" -c '[ "${BASH_VERSINFO[0]:-0}" -ge 4 ]'
}

_setup_fake_bin() {
  FAKE_BIN="$WORK_DIR/bin"
  mkdir -p "$FAKE_BIN"

  cat > "$FAKE_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$RS_TEST_STATE/calls.log"
if [ "${1:-}" = "config" ] && [ "${2:-}" = "current-context" ]; then
  cat "$RS_TEST_STATE/kube-context"
elif [ "${1:-}" = "config" ] && [ "${2:-}" = "use-context" ]; then
  echo "${3:-}" > "$RS_TEST_STATE/kube-context"
fi
exit 0
EOF

  cat > "$FAKE_BIN/helm" <<'EOF'
#!/usr/bin/env bash
echo "helm $*" >> "$RS_TEST_STATE/calls.log"
case "$*" in
  *"show values"*) echo "{}"; exit 0 ;;
esac
if [ "${RS_STUB_HELM_FAIL:-0}" = "1" ]; then
  case "$*" in *upgrade*) exit 1 ;; esac
fi
exit 0
EOF

  cat > "$FAKE_BIN/kind" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "version" ]; then echo "0.31.0"; fi
exit 0
EOF

  cat > "$FAKE_BIN/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$RS_TEST_STATE/calls.log"
exit 0
EOF

  chmod +x "$FAKE_BIN"/*
}

_setup_fake_engine() {
  FAKE_SCRIPTS="$WORK_DIR/engine/scripts"
  mkdir -p "$FAKE_SCRIPTS/lib"
  cp "$SCRIPTS_DIR/run-scenario.sh" "$FAKE_SCRIPTS/"
  for f in "$SCRIPTS_DIR/lib/"*; do
    [ -e "$f" ] || continue
    ln -sf "$f" "$FAKE_SCRIPTS/lib/$(basename "$f")"
  done
  ln -sfn "$ENGINE_DIR/asserts" "$WORK_DIR/engine/asserts"

  cat > "$FAKE_SCRIPTS/cluster-up.sh" <<'EOF'
#!/usr/bin/env bash
echo "cluster-up" >> "$RS_TEST_STATE/calls.log"
[ "${RS_STUB_CLUSTER_UP_FAIL:-0}" = "1" ] && exit 1
exit 0
EOF

  cat > "$FAKE_SCRIPTS/apply-scenario.sh" <<'EOF'
#!/usr/bin/env bash
echo "apply-scenario" >> "$RS_TEST_STATE/calls.log"
if [ "${RS_STUB_APPLY_TERM:-0}" = "1" ]; then
  kill -TERM "$PPID"
fi
if [ "${RS_STUB_APPLY_INT:-0}" = "1" ]; then
  kill -INT "$PPID"
  exit 130
fi
exit 0
EOF

  cat > "$FAKE_SCRIPTS/cluster-down.sh" <<'EOF'
#!/usr/bin/env bash
echo "cluster-down" >> "$RS_TEST_STATE/calls.log"
exit 0
EOF
  chmod +x "$FAKE_SCRIPTS"/*.sh
}

_setup_fake_project() {
  FAKE_PROJECT="$WORK_DIR/project"
  mkdir -p "$FAKE_PROJECT/chart" "$FAKE_PROJECT/chart-test/asserts"
  echo "schema_version: 1" > "$FAKE_PROJECT/helm-testgrid-matrix.yaml"
  cat > "$FAKE_PROJECT/chart/Chart.yaml" <<'EOF'
apiVersion: v2
name: fake
version: 0.1.0
EOF
}

_run_scenario() {
  run env PATH="$FAKE_BIN:$PATH" \
      PROJECT_DIR="$FAKE_PROJECT" REPORTS_DIR="$WORK_DIR/reports" \
      CLUSTER_NAME=helm-testgrid-matrix-bats-char \
      KEEP_CLUSTER=0 KEEP_ON_FAILURE=0 \
      "$BASH_CMD" "$WORK_DIR/engine/scripts/run-scenario.sh" "$WORK_DIR/scenario.yaml"
}

_result_file() {
  local d
  d="$(find "$WORK_DIR/reports" -maxdepth 1 -type d -name 'scenario-*')"
  echo "$d/result.yaml"
}

# ---- end harness ----

# NAME EXIT: read a fixture log on stdin and install it as the consumer assert
# NAME. The assert prints the log and exits EXIT.
_assert() {
  local f="$FAKE_PROJECT/chart-test/asserts/$1.sh"
  {
    echo '#!/usr/bin/env bash'
    echo "cat <<'LOG'"
    cat
    echo 'LOG'
    echo "exit $2"
  } > "$f"
  chmod +x "$f"
}

# NAME...: scenario that runs the consumer asserts NAME... in order.
_scenario_of() {
  {
    cat <<'YAML'
id: rs-assert-results
cluster: { provider: kind }
product: { chart: ./chart, release: fake, namespace: default }
asserts:
YAML
    local n
    for n in "$@"; do echo "  - type: $n"; done
  } > "$WORK_DIR/scenario.yaml"
}

_statuses() { yq -o=json -I=0 '[.asserts[].status]' "$(_result_file)"; }

# _run_scenario hard-codes KEEP_CLUSTER=0 KEEP_ON_FAILURE=0, so the KEEP_*
# cases need their own runner. Args: KEEP_CLUSTER KEEP_ON_FAILURE.
_run_scenario_keep() {
  run env PATH="$FAKE_BIN:$PATH" \
      PROJECT_DIR="$FAKE_PROJECT" REPORTS_DIR="$WORK_DIR/reports" \
      CLUSTER_NAME=helm-testgrid-matrix-bats-char \
      KEEP_CLUSTER="$1" KEEP_ON_FAILURE="$2" \
      "$BASH_CMD" "$WORK_DIR/engine/scripts/run-scenario.sh" "$WORK_DIR/scenario.yaml"
}

_calls() { grep -c -E "$1" "$RS_TEST_STATE/calls.log" || true; }

# ---------------------------------------------------------------------------

@test "last ASSERTION_RESULT wins: PASS then FAIL ends FAIL" {
  printf 'ASSERTION_RESULT: PASS\nASSERTION_RESULT: FAIL\n' | _assert a1 0
  _scenario_of a1
  _run_scenario
  [ "$status" -eq 1 ]
  [ "$(yq '.status' "$(_result_file)")" = "FAIL" ]
  [ "$(_statuses)" = '["FAIL"]' ]
}

@test "last ASSERTION_RESULT wins: FAIL then PASS overrides a non-zero exit" {
  printf 'ASSERTION_RESULT: FAIL\nASSERTION_RESULT: PASS\n' | _assert a1 1
  _scenario_of a1
  _run_scenario
  [ "$status" -eq 0 ]
  [ "$(yq '.status' "$(_result_file)")" = "PASS" ]
  [ "$(_statuses)" = '["PASS"]' ]
}

@test "no marker or malformed marker: exit code decides" {
  echo 'boom' | _assert a1 0
  echo 'boom' | _assert a2 3
  echo 'ASSERTION_RESULT: BOGUS' | _assert a3 0
  _scenario_of a1 a2 a3
  _run_scenario
  [ "$status" -eq 1 ]
  [ "$(yq '.status' "$(_result_file)")" = "FAIL" ]
  [ "$(_statuses)" = '["PASS","FAIL","PASS"]' ]
}

@test "only an anchored marker counts, leading spaces allowed" {
  printf 'ASSERTION_RESULT: FAIL\nnote: ASSERTION_RESULT: PASS\n' | _assert a1 0
  echo '   ASSERTION_RESULT: PASS' | _assert a2 1
  _scenario_of a1 a2
  _run_scenario
  [ "$status" -eq 1 ]
  [ "$(yq '.status' "$(_result_file)")" = "FAIL" ]
  [ "$(_statuses)" = '["FAIL","PASS"]' ]
}

@test "SKIP does not mask FAIL and a later PASS or SKIP does not reset it" {
  echo 'ASSERTION_RESULT: SKIP' | _assert s1 0
  echo 'ASSERTION_RESULT: FAIL' | _assert f1 0
  echo 'ASSERTION_RESULT: SKIP' | _assert s2 0
  echo 'ASSERTION_RESULT: PASS' | _assert p1 0
  _scenario_of s1 f1 s2 p1
  _run_scenario
  [ "$status" -eq 1 ]
  [ "$(yq '.status' "$(_result_file)")" = "FAIL" ]
  # Four entries: the loop does not stop at the first FAIL.
  [ "$(_statuses)" = '["SKIP","FAIL","SKIP","PASS"]' ]
}

@test "PASS and SKIP only: scenario PASS" {
  echo 'ASSERTION_RESULT: PASS' | _assert p1 0
  echo 'ASSERTION_RESULT: SKIP' | _assert s1 0
  echo 'ASSERTION_RESULT: SKIP' | _assert s2 0
  _scenario_of p1 s1 s2
  _run_scenario
  [ "$status" -eq 0 ]
  [ "$(yq '.status' "$(_result_file)")" = "PASS" ]
  [ "$(_statuses)" = '["PASS","SKIP","SKIP"]' ]
}

@test "SIGINT (not only SIGTERM): INTERRUPTED, not FAIL" {
  echo 'ASSERTION_RESULT: PASS' | _assert a1 0
  _scenario_of a1
  RS_STUB_APPLY_INT=1 _run_scenario
  [ "$status" -ne 0 ]
  local rf; rf="$(_result_file)"
  [ "$(yq '.status' "$rf")" = "INTERRUPTED" ]
  [ "$(yq '.fail_stage' "$rf")" = "signal" ]
  [ "$(_calls '^cluster-down$')" -eq 1 ]
  ! grep -q -E '^helm .*upgrade' "$RS_TEST_STATE/calls.log"
  [[ "$output" == *"SIGINT/SIGTERM received"* ]]
}

# KEEP_ON_FAILURE=1 also covers a failed assert, not only fail() and signals.
@test "assert FAIL with KEEP_CLUSTER=0 KEEP_ON_FAILURE=1 keeps the cluster" {
  echo 'ASSERTION_RESULT: FAIL' | _assert a1 0
  _scenario_of a1
  _run_scenario_keep 0 1
  [ "$status" -eq 1 ]
  [ "$(yq '.status' "$(_result_file)")" = "FAIL" ]
  [ "$(_calls '^cluster-down$')" -eq 0 ]
  [[ "$output" == *"Keeping cluster after failure (KEEP_ON_FAILURE=1)"* ]]
}

@test "assert FAIL with KEEP_CLUSTER=0 KEEP_ON_FAILURE=0 tears the cluster down" {
  echo 'ASSERTION_RESULT: FAIL' | _assert a1 0
  _scenario_of a1
  _run_scenario_keep 0 0
  [ "$status" -eq 1 ]
  [ "$(yq '.status' "$(_result_file)")" = "FAIL" ]
  [ "$(_calls '^cluster-down$')" -eq 1 ]
  [[ "$output" == *"Tearing down cluster (KEEP_CLUSTER=0)"* ]]
}

@test "assert PASS with KEEP_CLUSTER=0 KEEP_ON_FAILURE=1 still tears the cluster down" {
  echo 'ASSERTION_RESULT: PASS' | _assert a1 0
  _scenario_of a1
  _run_scenario_keep 0 1
  [ "$status" -eq 0 ]
  [ "$(yq '.status' "$(_result_file)")" = "PASS" ]
  [ "$(_calls '^cluster-down$')" -eq 1 ]
}

@test "assert FAIL with KEEP_CLUSTER=1 keeps the cluster" {
  echo 'ASSERTION_RESULT: FAIL' | _assert a1 0
  _scenario_of a1
  _run_scenario_keep 1 0
  [ "$status" -eq 1 ]
  [ "$(_calls '^cluster-down$')" -eq 0 ]
  [[ "$output" == *"Keeping cluster (KEEP_CLUSTER=1)"* ]]
}

@test "assert SKIP is not a failure: KEEP_CLUSTER=0 KEEP_ON_FAILURE=1 tears the cluster down" {
  echo 'ASSERTION_RESULT: SKIP' | _assert s1 0
  _scenario_of s1
  _run_scenario_keep 0 1
  [ "$status" -eq 0 ]
  [ "$(yq '.status' "$(_result_file)")" = "PASS" ]
  [ "$(_statuses)" = '["SKIP"]' ]
  [ "$(_calls '^cluster-down$')" -eq 1 ]
}

@test "SIGINT with KEEP_ON_FAILURE=1 keeps the cluster" {
  echo 'ASSERTION_RESULT: PASS' | _assert a1 0
  _scenario_of a1
  RS_STUB_APPLY_INT=1 _run_scenario_keep 0 1
  [ "$status" -ne 0 ]
  [ "$(yq '.status' "$(_result_file)")" = "INTERRUPTED" ]
  [ "$(_calls '^cluster-down$')" -eq 0 ]
  [[ "$output" == *"Keeping cluster after interrupt"* ]]
}
