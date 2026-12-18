#!/usr/bin/env bats
# scenario-id-collision.bats — the scenario id collision check in
# engine/scripts/run-scenario.sh (VAL-ENGINE-029) counts only result dirs of the
# exact id, not dirs of a sibling id such as <id>-k3d.
#
# Hermetic: the REAL run-scenario.sh runs from a temp engine dir with stub
# kubectl/helm/kind/docker on PATH and stub cluster scripts. No cluster, no network.
# Harness copied from run-scenario-terminal-states.bats.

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

# Run id dir that holds the earlier results of the same run.
RUN="run-20261218-192004"

_run_in_run_dir() {
  export RUN_ID="$RUN"
  mkdir -p "$WORK_DIR/reports/$RUN"
  local d
  for d in "$@"; do mkdir -p "$WORK_DIR/reports/$RUN/$d"; done
  run env PATH="$FAKE_BIN:$PATH" RUN_ID="$RUN" \
      PROJECT_DIR="$FAKE_PROJECT" REPORTS_DIR="$WORK_DIR/reports" \
      CLUSTER_NAME=helm-testgrid-matrix-bats-char \
      KEEP_CLUSTER=0 KEEP_ON_FAILURE=0 \
      "$BASH_CMD" "$WORK_DIR/engine/scripts/run-scenario.sh" "$WORK_DIR/scenario.yaml"
}

# Names of the result dirs that the run made (not the pre-created ones). A run without
# collision writes under the reports root, a collision run under the run dir.
_new_dirs() {
  find "$WORK_DIR/reports" -maxdepth 2 -type d -name 'scenario-minimal-*' \
    | sed 's|.*/||' | grep -v -E -- '-20261218-192004$' | sort || true
}

@test "sibling id dir is not a collision" {
  _write_scenario minimal kind
  _run_in_run_dir scenario-minimal-k3d-20261218-192004
  [ "$status" -eq 0 ]
  [[ "$output" != *"scenario id collision"* ]]
  [ "$(_new_dirs | wc -l | tr -d ' ')" = "1" ]
  _new_dirs | grep -E -q '^scenario-minimal-[0-9]{8}-[0-9]{6}$'
}

@test "same id dir is a collision with suffix -2" {
  _write_scenario minimal kind
  _run_in_run_dir scenario-minimal-20261218-192004
  [ "$status" -eq 0 ]
  [[ "$output" == *"minimal already has 1 result dir(s); using suffix -2"* ]]
  [ "$(_new_dirs | wc -l | tr -d ' ')" = "1" ]
  _new_dirs | grep -E -q '^scenario-minimal-[0-9]{8}-[0-9]{6}-2$'
}

@test "sibling id dir adds nothing to the collision count" {
  _write_scenario minimal kind
  _run_in_run_dir scenario-minimal-20261218-192004 scenario-minimal-k3d-20261218-192004
  [ "$status" -eq 0 ]
  [[ "$output" == *"minimal already has 1 result dir(s); using suffix -2"* ]]
  _new_dirs | grep -E -q '^scenario-minimal-[0-9]{8}-[0-9]{6}-2$'
}
