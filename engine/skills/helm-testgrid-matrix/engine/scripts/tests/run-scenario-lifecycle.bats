#!/usr/bin/env bats
# run-scenario-lifecycle.bats — characterization of the kube-context
# save/restore and the KEEP_CLUSTER / KEEP_ON_FAILURE teardown semantics of
# engine/scripts/run-scenario.sh.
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

@test "context: pinned to the scenario cluster, then restored on PASS" {
  _write_scenario ctx-pass kind
  _run_scenario
  [ "$status" -eq 0 ]
  grep -q '^kubectl config use-context kind-helm-testgrid-matrix-bats-char$' "$RS_TEST_STATE/calls.log"
  [ "$(grep '^kubectl config use-context' "$RS_TEST_STATE/calls.log" | tail -1)" = "kubectl config use-context original-context" ]
  [ "$(cat "$RS_TEST_STATE/kube-context")" = "original-context" ]
}

@test "context: restored after a failure too" {
  _write_scenario ctx-fail kind
  RS_STUB_HELM_FAIL=1 _run_scenario
  [ "$status" -ne 0 ]
  grep -q '^kubectl config use-context kind-helm-testgrid-matrix-bats-char$' "$RS_TEST_STATE/calls.log"
  [ "$(cat "$RS_TEST_STATE/kube-context")" = "original-context" ]
}

@test "KEEP_CLUSTER=1: success keeps the cluster" {
  _write_scenario keep-ok kind
  _run_scenario_keep 1 0
  [ "$status" -eq 0 ]
  [ "$(_calls '^cluster-down$')" -eq 0 ]
  [[ "$output" == *"Keeping cluster (KEEP_CLUSTER=1)"* ]]
}

@test "KEEP_CLUSTER=0: success tears the cluster down exactly once" {
  _write_scenario down-ok kind
  _run_scenario_keep 0 0
  [ "$status" -eq 0 ]
  [ "$(_calls '^cluster-down$')" -eq 1 ]
}

@test "KEEP_ON_FAILURE=1: failure keeps the cluster" {
  _write_scenario keep-fail kind
  RS_STUB_HELM_FAIL=1 _run_scenario_keep 0 1
  [ "$status" -ne 0 ]
  [ "$(_calls '^cluster-down$')" -eq 0 ]
  [[ "$output" == *"Keeping cluster after failure"* ]]
}

@test "KEEP_ON_FAILURE=1: signal keeps the cluster" {
  _write_scenario keep-term kind
  RS_STUB_APPLY_TERM=1 _run_scenario_keep 0 1
  [ "$status" -ne 0 ]
  [ "$(_calls '^cluster-down$')" -eq 0 ]
  [[ "$output" == *"Keeping cluster after interrupt"* ]]
}

@test "KEEP_CLUSTER=1 does not protect a failure (only KEEP_ON_FAILURE does)" {
  _write_scenario keep-nofail kind
  RS_STUB_HELM_FAIL=1 _run_scenario_keep 1 0
  [ "$status" -ne 0 ]
  [ "$(_calls '^cluster-down$')" -eq 1 ]
  [[ "$output" == *"Tearing down cluster after failure"* ]]
}
