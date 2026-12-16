#!/usr/bin/env bats
# product-install-diagnostics.bats — when the product `helm upgrade --install`
# fails, result.yaml fail_msg carries a one-line cause derived from pod status,
# and product-pods.txt / product-events.txt land in the logs dir.
# Same hermetic harness as run-scenario-terminal-states.bats (stub kubectl/helm).

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ENGINE_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"

  WORK_DIR="$(mktemp -d)"
  export RS_TEST_STATE="$WORK_DIR/state"
  mkdir -p "$RS_TEST_STATE"
  echo "original-context" > "$RS_TEST_STATE/kube-context"

  BASH_CMD="$(command -v bash)"
  if [ -x /opt/homebrew/bin/bash ]; then
    BASH_CMD=/opt/homebrew/bin/bash
  fi

  FAKE_BIN="$WORK_DIR/bin"
  mkdir -p "$FAKE_BIN"

  # kubectl: `get pods -o json` prints $RS_PODS_JSON; other gets print a line,
  # or exit 1 when RS_KUBECTL_GET_FAIL=1.
  cat > "$FAKE_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "config" ] && [ "${2:-}" = "current-context" ]; then
  cat "$RS_TEST_STATE/kube-context"; exit 0
elif [ "${1:-}" = "config" ] && [ "${2:-}" = "use-context" ]; then
  echo "${3:-}" > "$RS_TEST_STATE/kube-context"; exit 0
fi
case "$*" in
  *" get ns "*|*" create ns "*) exit 0 ;;
  *" get "*)
    [ "${RS_KUBECTL_GET_FAIL:-0}" = "1" ] && exit 1
    case "$*" in
      *"get pods"*"-o json"*) cat "$RS_TEST_STATE/pods.json" ;;
      *) echo "stub-output" ;;
    esac ;;
esac
exit 0
EOF

  cat > "$FAKE_BIN/helm" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"show values"*) echo "{}"; exit 0 ;;
  *upgrade*) exit 1 ;;
esac
exit 0
EOF

  cat > "$FAKE_BIN/kind" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = "version" ] && echo "0.31.0"
exit 0
EOF
  cat > "$FAKE_BIN/docker" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$FAKE_BIN"/*

  FAKE_SCRIPTS="$WORK_DIR/engine/scripts"
  mkdir -p "$FAKE_SCRIPTS/lib"
  cp "$SCRIPTS_DIR/run-scenario.sh" "$FAKE_SCRIPTS/"
  for f in "$SCRIPTS_DIR/lib/"*; do
    [ -e "$f" ] || continue
    ln -sf "$f" "$FAKE_SCRIPTS/lib/$(basename "$f")"
  done
  ln -sfn "$ENGINE_DIR/asserts" "$WORK_DIR/engine/asserts"
  for s in cluster-up apply-scenario cluster-down; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_SCRIPTS/$s.sh"
  done
  chmod +x "$FAKE_SCRIPTS"/*.sh

  FAKE_PROJECT="$WORK_DIR/project"
  mkdir -p "$FAKE_PROJECT/chart" "$FAKE_PROJECT/chart-test/asserts"
  echo "schema_version: 1" > "$FAKE_PROJECT/helm-testgrid-matrix.yaml"
  printf 'apiVersion: v2\nname: fake\nversion: 0.1.0\n' > "$FAKE_PROJECT/chart/Chart.yaml"
  cat > "$WORK_DIR/scenario.yaml" <<'EOF'
id: install-diag
cluster: { provider: kind }
product: { chart: ./chart, release: fake, namespace: default }
asserts:
  - type: char-probe
EOF
}

teardown() {
  rm -rf "$WORK_DIR" 2>/dev/null || true
}

_run_scenario() {
  run env PATH="$FAKE_BIN:$PATH" \
      PROJECT_DIR="$FAKE_PROJECT" REPORTS_DIR="$WORK_DIR/reports" \
      CLUSTER_NAME=helm-testgrid-matrix-bats-diag \
      KEEP_CLUSTER=0 KEEP_ON_FAILURE=0 \
      "$BASH_CMD" "$WORK_DIR/engine/scripts/run-scenario.sh" "$WORK_DIR/scenario.yaml"
}

_report_dir() {
  find "$WORK_DIR/reports" -maxdepth 1 -type d -name 'scenario-*'
}

_old_msg() {
  echo "helm install failed; see $(_report_dir)/artifacts/logs/product-install.log"
}

@test "waiting container ImagePullBackOff is named in fail_msg; pods/events saved" {
  cat > "$RS_TEST_STATE/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"web-0"},"status":{"containerStatuses":[
  {"name":"app","state":{"waiting":{"reason":"ImagePullBackOff","message":"x"}}}]}}]}
EOF
  _run_scenario
  [ "$status" -ne 0 ]
  local rf; rf="$(_report_dir)/result.yaml"
  [ "$(yq '.status' "$rf")" = "FAIL" ]
  [ "$(yq '.fail_stage' "$rf")" = "product-install" ]
  local msg; msg="$(yq '.fail_msg' "$rf")"
  [[ "$msg" == *"helm install failed; see "* ]]
  [[ "$msg" == *"(cause: pod web-0 container app is waiting: ImagePullBackOff; events: "*"/product-events.txt)"* ]]
  local ld; ld="$(_report_dir)/artifacts/logs"
  [ -f "$ld/product-pods.txt" ]
  [ -f "$ld/product-events.txt" ]
}

@test "init container waiting reason is named" {
  cat > "$RS_TEST_STATE/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"web-0"},"status":{
  "initContainerStatuses":[{"name":"setup","state":{"waiting":{"reason":"CreateContainerConfigError"}}}],
  "containerStatuses":[{"name":"app","state":{"waiting":{"reason":"PodInitializing"}}}]}}]}
EOF
  _run_scenario
  [ "$status" -ne 0 ]
  local msg; msg="$(yq '.fail_msg' "$(_report_dir)/result.yaml")"
  [[ "$msg" == *"pod web-0 container setup is waiting: CreateContainerConfigError"* ]]
}

@test "unschedulable pod is named" {
  cat > "$RS_TEST_STATE/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"web-0"},"status":{"phase":"Pending","conditions":[
  {"type":"PodScheduled","status":"False","reason":"Unschedulable","message":"0/1 nodes"}]}}]}
EOF
  _run_scenario
  [ "$status" -ne 0 ]
  local msg; msg="$(yq '.fail_msg' "$(_report_dir)/result.yaml")"
  [[ "$msg" == *"pod web-0 is not scheduled: Unschedulable"* ]]
}

@test "kubectl get failing keeps the old fail_msg and exit code" {
  cat > "$RS_TEST_STATE/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"web-0"},"status":{"containerStatuses":[
  {"name":"app","state":{"waiting":{"reason":"ImagePullBackOff"}}}]}}]}
EOF
  _run_scenario
  local with_cause_status="$status"
  rm -rf "$WORK_DIR/reports"

  RS_KUBECTL_GET_FAIL=1 _run_scenario
  [ "$status" -eq "$with_cause_status" ]
  local rf; rf="$(_report_dir)/result.yaml"
  [ "$(yq '.status' "$rf")" = "FAIL" ]
  [ "$(yq '.fail_stage' "$rf")" = "product-install" ]
  [ "$(yq '.fail_msg' "$rf")" = "$(_old_msg)" ]
  [[ "$(yq '.fail_msg' "$rf")" != *"cause:"* ]]
}

@test "waiting message text never reaches result.yaml" {
  cat > "$RS_TEST_STATE/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"web-0"},"status":{"containerStatuses":[
  {"name":"app","state":{"waiting":{"reason":"CreateContainerConfigError","message":"env SECRET-TOKEN-123"}}}]}}]}
EOF
  _run_scenario
  [ "$status" -ne 0 ]
  local rf; rf="$(_report_dir)/result.yaml"
  [[ "$(yq '.fail_msg' "$rf")" == *"CreateContainerConfigError"* ]]
  ! grep -q 'SECRET-TOKEN-123' "$rf"
}

@test "a real cause beats an earlier ContainerCreating in another pod" {
  cat > "$RS_TEST_STATE/pods.json" <<'EOF2'
{"items":[
 {"metadata":{"name":"api-0"},"status":{"containerStatuses":[
  {"name":"app","state":{"waiting":{"reason":"ContainerCreating"}}}]}},
 {"metadata":{"name":"web-0"},"status":{"containerStatuses":[
  {"name":"app","state":{"waiting":{"reason":"ImagePullBackOff"}}}]}}]}
EOF2
  _run_scenario
  [ "$status" -ne 0 ]
  local msg; msg="$(yq '.fail_msg' "$(_report_dir)/result.yaml")"
  [[ "$msg" == *"cause: pod web-0 container app is waiting: ImagePullBackOff"* ]]
}

@test "ContainerCreating is reported when it is the only waiting reason" {
  cat > "$RS_TEST_STATE/pods.json" <<'EOF2'
{"items":[{"metadata":{"name":"api-0"},"status":{"containerStatuses":[
  {"name":"app","state":{"waiting":{"reason":"ContainerCreating"}}}]}}]}
EOF2
  _run_scenario
  [ "$status" -ne 0 ]
  local msg; msg="$(yq '.fail_msg' "$(_report_dir)/result.yaml")"
  [[ "$msg" == *"is waiting: ContainerCreating"* ]]
}
