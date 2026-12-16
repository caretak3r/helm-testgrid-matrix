#!/usr/bin/env bats
# Tests for run-scenario.sh scenario-load validation of assert fields.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
RUN_SCENARIO="$REPO_ROOT/engine/scripts/run-scenario.sh"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/scenario-load-validation-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"

  cat > "$STUB_BIN/helm" <<'STUBEOF'
#!/usr/bin/env bash
echo "helm should not be called after scenario-load validation fails" >&2
exit 2
STUBEOF
  chmod +x "$STUB_BIN/helm"

  cat > "$STUB_BIN/kubectl" <<'STUBEOF'
#!/usr/bin/env bash
if [ "${1:-}" = "config" ] && [ "${2:-}" = "current-context" ]; then
  echo "test-context"
  exit 0
fi
echo "kubectl should not be called after scenario-load validation fails" >&2
exit 2
STUBEOF
  chmod +x "$STUB_BIN/kubectl"
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/scenario-load-validation-dummy}" 2>/dev/null || true
}

@test "run-scenario rejects assert selector metacharacters during scenario load" {
  local sentinel="$TEST_TMPDIR/selector-injection-ran"
  local s="$TEST_TMPDIR/invalid-selector.yaml"

  cat > "$s" <<EOF
id: invalid-selector
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: pods-ready
    namespace: sample
    selector: "app=demo\"; touch \"$sentinel\"; #"
    timeout: 1s
    retries: 0
EOF

  run env PATH="$STUB_BIN:$PATH" \
    CLUSTER_NAME="helm-testgrid-matrix-validation" \
    REPORTS_DIR="$TEST_TMPDIR/reports" \
    "$RUN_SCENARIO" "$s"

  [ $status -ne 0 ]
  [[ "$output" == *"asserts[0].selector"* ]]
  [[ "$output" == *"disallowed characters"* ]]
  [ ! -e "$sentinel" ]
  [ ! -d "$TEST_TMPDIR/reports" ]
}

@test "run-scenario rejects product release metacharacters during scenario load" {
  local s="$TEST_TMPDIR/invalid-release.yaml"

  cat > "$s" <<'EOF'
id: invalid-release
cluster:
  provider: kind
product:
  chart: chart
  release: 'test-release$(touch /tmp/should-not-run)'
  namespace: sample
asserts:
  - type: pods-ready
    namespace: sample
    timeout: 1s
    retries: 0
EOF

  run env PATH="$STUB_BIN:$PATH" \
    CLUSTER_NAME="helm-testgrid-matrix-validation" \
    REPORTS_DIR="$TEST_TMPDIR/reports" \
    "$RUN_SCENARIO" "$s"

  [ $status -ne 0 ]
  [[ "$output" == *"product.release"* ]]
  [[ "$output" == *"disallowed characters"* ]]
  [ ! -d "$TEST_TMPDIR/reports" ]
}

# Writes a scenario with the given id / assert type / extra assert line, runs
# the runner against it, and leaves $status / $output for the caller.
run_runner_with() {
  local id="$1" atype="$2" extra="${3:-}"
  local s="$TEST_TMPDIR/injection.yaml"
  cat > "$s" <<EOF2
id: ${id}
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: ${atype}
    namespace: sample
    ${extra}
    timeout: 1s
    retries: 0
EOF2
  run env PATH="$STUB_BIN:$PATH" \
    CLUSTER_NAME="helm-testgrid-matrix-validation" \
    REPORTS_DIR="$TEST_TMPDIR/reports" \
    "$RUN_SCENARIO" "$s"
}

@test "run-scenario rejects a path-traversal scenario id before creating any report dir" {
  run_runner_with '../evil-escape' pods-ready
  [ $status -ne 0 ]
  [[ "$output" == *"scenario id must match"* ]]
  [ ! -d "$TEST_TMPDIR/reports" ]
  [ ! -e "$TEST_TMPDIR/evil-escape" ]
}

@test "run-scenario rejects a scenario id containing a newline" {
  run_runner_with '"ok\nsecond-line"' pods-ready
  [ $status -ne 0 ]
  [[ "$output" == *"scenario id must match"* ]]
  [ ! -d "$TEST_TMPDIR/reports" ]
}

@test "run-scenario rejects an assert type used as a path" {
  run_runner_with injection '"../../scripts/cluster-down"'
  [ $status -ne 0 ]
  [[ "$output" == *"asserts[0].type must match"* ]]
  [ ! -d "$TEST_TMPDIR/reports" ]
}

@test "run-scenario rejects metacharacters in the service field" {
  local sentinel="$TEST_TMPDIR/pwned"
  run_runner_with injection service-reachable "service: \"x.ns'; touch $sentinel; '\""
  [ $status -ne 0 ]
  [[ "$output" == *"asserts[0].service"* ]]
  [[ "$output" == *"disallowed characters"* ]]
  [ ! -e "$sentinel" ]
  [ ! -d "$TEST_TMPDIR/reports" ]
}

@test "run-scenario rejects metacharacters in tls_host" {
  run_runner_with injection tls-cert-valid "tls_host: 'h\$(id)'"
  [ $status -ne 0 ]
  [[ "$output" == *"asserts[0].tls_host"* ]]
  [[ "$output" == *"disallowed characters"* ]]
}

@test "run-scenario rejects '..' and newlines in assert namespace" {
  run_runner_with injection pods-ready 'service: "a..b"'
  [ $status -ne 0 ]
  [[ "$output" == *"asserts[0].service"* ]]

  local s="$TEST_TMPDIR/ns-newline.yaml"
  cat > "$s" <<'EOF2'
id: ns-newline
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: "sample\nother"
asserts:
  - type: pods-ready
EOF2
  run env PATH="$STUB_BIN:$PATH" REPORTS_DIR="$TEST_TMPDIR/reports" "$RUN_SCENARIO" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"product.namespace"* ]]
  [ ! -d "$TEST_TMPDIR/reports" ]
}
