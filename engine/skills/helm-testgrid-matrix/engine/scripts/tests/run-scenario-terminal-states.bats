#!/usr/bin/env bats
# run-scenario-terminal-states.bats — characterization of the terminal states
# engine/scripts/run-scenario.sh writes to result.yaml (PASS, FAIL with and
# without fail_stage, INTERRUPTED, assert-level SKIP, cloud early exit).
#
# Hermetic: the REAL run-scenario.sh runs from a temp engine dir with stub
# kubectl/helm/kind on PATH and recording stubs for cluster-up.sh,
# apply-scenario.sh and cluster-down.sh. No cluster, no network.

# ---- harness (copied verbatim into run-scenario-lifecycle.bats) ----

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ENGINE_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"

  WORK_DIR="$(mktemp -d)"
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

teardown() {
  rm -rf "$WORK_DIR" 2>/dev/null || true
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
  ln -sfn "$ENGINE_DIR/defaults" "$WORK_DIR/engine/defaults"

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
  cat > "$FAKE_PROJECT/chart-test/asserts/char-probe.sh" <<'EOF'
#!/usr/bin/env bash
echo "probe ran"
echo "ASSERTION_RESULT: ${RS_STUB_ASSERT_RESULT:-PASS}"
exit 0
EOF
  chmod +x "$FAKE_PROJECT/chart-test/asserts/char-probe.sh"
}

_write_scenario() {
  local id="$1" provider="$2"
  cat > "$WORK_DIR/scenario.yaml" <<EOF
id: $id
cluster: { provider: $provider }
product: { chart: ./chart, release: fake, namespace: default }
asserts:
  - type: char-probe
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

_line_of() {
  grep -n -E "$1" "$RS_TEST_STATE/calls.log" | head -1 | cut -d: -f1
}

# ---------------------------------------------------------------------------

@test "harness: PASS run produces a parseable result.yaml" {
  _write_scenario char-pass kind
  _run_scenario
  [ "$status" -eq 0 ]
  yq '.' "$(_result_file)" >/dev/null
}

@test "PASS: status, asserts and call order" {
  _write_scenario char-pass kind
  _run_scenario
  [ "$status" -eq 0 ]
  local rf; rf="$(_result_file)"
  yq '.' "$rf" >/dev/null
  [ "$(yq '.status' "$rf")" = "PASS" ]
  [ "$(yq '.scenario_id' "$rf")" = "char-pass" ]
  [ -n "$(yq '.started_at // ""' "$rf")" ]
  [ -n "$(yq '.finished_at // ""' "$rf")" ]
  [ -n "$(yq '.log_dir // ""' "$rf")" ]
  [ "$(yq '.asserts[0].type' "$rf")" = "char-probe" ]
  [ "$(yq '.asserts[0].status' "$rf")" = "PASS" ]

  local up apply inst down
  up="$(_line_of '^cluster-up$')"
  apply="$(_line_of '^apply-scenario$')"
  inst="$(_line_of '^helm .*upgrade')"
  down="$(_line_of '^cluster-down$')"
  [ -n "$up" ] && [ -n "$apply" ] && [ -n "$inst" ] && [ -n "$down" ]
  [ "$up" -lt "$apply" ]
  [ "$apply" -lt "$inst" ]
  [ "$inst" -lt "$down" ]
}

@test "FAIL: helm upgrade failure -> fail_stage product-install, cluster torn down" {
  _write_scenario char-fail kind
  RS_STUB_HELM_FAIL=1 _run_scenario
  [ "$status" -ne 0 ]
  local rf; rf="$(_result_file)"
  yq '.' "$rf" >/dev/null
  [ "$(yq '.status' "$rf")" = "FAIL" ]
  [ "$(yq '.fail_stage' "$rf")" = "product-install" ]
  [ -n "$(yq '.fail_msg // ""' "$rf")" ]
  grep -q '^cluster-down$' "$RS_TEST_STATE/calls.log"
}

@test "FAIL: cluster-up failure -> fail_stage cluster-up" {
  _write_scenario char-fail-up kind
  RS_STUB_CLUSTER_UP_FAIL=1 _run_scenario
  [ "$status" -ne 0 ]
  local rf; rf="$(_result_file)"
  yq '.' "$rf" >/dev/null
  [ "$(yq '.status' "$rf")" = "FAIL" ]
  [ "$(yq '.fail_stage' "$rf")" = "cluster-up" ]
}

@test "FAIL via assert: no fail_stage is written today" {
  _write_scenario char-assert-fail kind
  RS_STUB_ASSERT_RESULT=FAIL _run_scenario
  [ "$status" -ne 0 ]
  local rf; rf="$(_result_file)"
  yq '.' "$rf" >/dev/null
  [ "$(yq '.status' "$rf")" = "FAIL" ]
  # Characterization: the assert-loop FAIL path records no stage.
  [ "$(yq 'has("fail_stage")' "$rf")" = "false" ]
  [ "$(yq '.asserts[0].status' "$rf")" = "FAIL" ]
}

@test "INTERRUPTED: SIGTERM during apply-scenario -> status INTERRUPTED, stage signal" {
  _write_scenario char-term kind
  RS_STUB_APPLY_TERM=1 _run_scenario
  [ "$status" -ne 0 ]
  local rf; rf="$(_result_file)"
  yq '.' "$rf" >/dev/null
  [ "$(yq '.status' "$rf")" = "INTERRUPTED" ]
  [ "$(yq '.fail_stage' "$rf")" = "signal" ]
  grep -q '^cluster-down$' "$RS_TEST_STATE/calls.log"
  ! grep -q -E '^helm .*upgrade' "$RS_TEST_STATE/calls.log"
}

@test "SKIP: assert-level SKIP is non-failing and the scenario stays PASS" {
  _write_scenario char-skip kind
  RS_STUB_ASSERT_RESULT=SKIP _run_scenario
  [ "$status" -eq 0 ]
  local rf; rf="$(_result_file)"
  yq '.' "$rf" >/dev/null
  [ "$(yq '.asserts[0].status' "$rf")" = "SKIP" ]
  # No scenario-level SKIP exists in run-scenario.sh at HEAD (VAL-CROSS-003:
  # SKIP is non-failing); only agent-written results can carry one.
  [ "$(yq '.status' "$rf")" = "PASS" ]
}

@test "cloud provider: authored-only early exit, no report dir, no cluster-up" {
  _write_scenario cloudy gke
  _run_scenario
  [ "$status" -eq 0 ]
  [[ "$output" == *"authored only"* ]]
  # Producer contract that dispatch's AUTHORED classification depends on.
  [ "$(find "$WORK_DIR/reports" -maxdepth 1 -type d -name 'scenario-*' 2>/dev/null | wc -l | tr -d ' ')" -eq 0 ]
  ! grep -q '^cluster-up$' "$RS_TEST_STATE/calls.log"
}

@test "report dir name carries the UTC time, whatever TZ is set" {
  _write_scenario char-utc kind
  local before after stamp
  before="$(date -u +%Y%m%d-%H)"
  TZ=Etc/GMT-14 _run_scenario
  after="$(date -u +%Y%m%d-%H)"
  [ "$status" -eq 0 ]
  stamp="$(basename "$(dirname "$(_result_file)")")"
  stamp="${stamp#scenario-char-utc-}"
  [[ "$stamp" == "$before"* || "$stamp" == "$after"* ]]
}
