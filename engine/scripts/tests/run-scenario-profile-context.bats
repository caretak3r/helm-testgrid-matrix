#!/usr/bin/env bats
# run-scenario-profile-context.bats — a profile run (CTS_PROFILE_NAMESPACE set)
# shares one kubeconfig with its parallel siblings. `kubectl config use-context`
# writes that file under a lock and fails when a sibling holds it, so a healthy
# cluster showed a false FAIL at cluster-up. A profile run must never switch the
# context; every call names the context itself. Default runs keep switching.
#
# Hermetic: the REAL run-scenario.sh runs from a temp engine dir with stub
# kubectl/helm/kind on PATH. The kubectl stub FAILS on use-context under the
# profile env. No cluster, no network. The `kubectl config` calls run through the
# real kubectl when RS_REAL_KUBECTL is set (read-only calls on temp files).


setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ENGINE_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"

  WORK_DIR="$(mktemp -d)"
  export RS_TEST_STATE="$WORK_DIR/state"
  mkdir -p "$RS_TEST_STATE" "$WORK_DIR/tmp"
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
if [ "${1:-}" = "config" ] && [ "${2:-}" = "view" ] && [ "${RS_STUB_VIEW_FAIL:-0}" = "1" ]; then
  echo "error: cannot view" >&2
  exit 1
fi
if [ "${1:-}" = "config" ] && [ "${2:-}" != "use-context" ] && [ -n "${RS_REAL_KUBECTL:-}" ]; then
  exec "$RS_REAL_KUBECTL" "$@"
fi
if [ "${1:-}" = "config" ] && [ "${2:-}" = "view" ]; then
  printf 'apiVersion: v1\nkind: Config\n'
elif [ "${1:-}" = "config" ] && [ "${2:-}" = "current-context" ]; then
  cat "$RS_TEST_STATE/kube-context"
elif [ "${1:-}" = "config" ] && [ "${2:-}" = "use-context" ]; then
  if [ -n "${CTS_PROFILE_NAMESPACE:-}" ]; then
    echo "error: open $KUBECONFIG.lock: file exists" >&2
    exit 1
  fi
  echo "${3:-}" > "$RS_TEST_STATE/kube-context"
elif [ "${1:-}" = "config" ] && [ "${2:-}" = "get-contexts" ]; then
  [ "${RS_STUB_NO_CONTEXT:-0}" = "1" ] && { echo "error: context ${*: -1} not found" >&2; exit 1; }
  echo "${*: -1}"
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
echo "${KUBECONFIG:-}" > "$RS_TEST_STATE/apply-kubeconfig"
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
      TMPDIR="$WORK_DIR/tmp" KUBECONFIG="$WORK_DIR/kubeconfig" \
      "$BASH_CMD" "$WORK_DIR/engine/scripts/run-scenario.sh" "$WORK_DIR/scenario.yaml"
}

_result_file() {
  local d
  d="$(find "$WORK_DIR/reports" -maxdepth 1 -type d -name 'scenario-*')"
  echo "$d/result.yaml"
}


_calls() { grep -c -E "$1" "$RS_TEST_STATE/calls.log" || true; }

# Profile env as dispatch-swarm.sh sets it for a runner on a ready profile cluster.
_run_profile() {
  run env PATH="$FAKE_BIN:$PATH" \
      PROJECT_DIR="$FAKE_PROJECT" REPORTS_DIR="$WORK_DIR/reports" \
      CLUSTER_NAME=helm-testgrid-matrix-bats-char \
      KEEP_CLUSTER=1 KEEP_ON_FAILURE=1 \
      KUBE_CONTEXT=kind-helm-testgrid-matrix-bats-char \
      CTS_PROFILE_NAMESPACE=htm-at5-1 KUBECONFIG="$WORK_DIR/kubeconfig" \
      TMPDIR="$WORK_DIR/tmp" \
      "$BASH_CMD" "$WORK_DIR/engine/scripts/run-scenario.sh" "$WORK_DIR/scenario.yaml"
}

# Source kubeconfig as a user has it: a decoy is the current context.
_write_decoy_kubeconfig() {
  cat > "$WORK_DIR/kubeconfig" <<'EOF'
apiVersion: v1
kind: Config
current-context: decoy-prod
clusters:
- {name: c-decoy, cluster: {server: "https://127.0.0.1:1"}}
- {name: c-run, cluster: {server: "https://127.0.0.1:2"}}
users:
- {name: u-decoy, user: {token: t-decoy}}
- {name: u-run, user: {token: t-run}}
contexts:
- {name: decoy-prod, context: {cluster: c-decoy, user: u-decoy}}
- {name: kind-helm-testgrid-matrix-bats-char, context: {cluster: c-run, user: u-run}}
EOF
  RS_REAL_KUBECTL="$(command -v kubectl || true)"
  [ -n "$RS_REAL_KUBECTL" ] || skip "kubectl not installed"
  export RS_REAL_KUBECTL
}

# An assert that records what a consumer script sees with a bare kubectl.
_write_probe_assert() {
  cat > "$FAKE_PROJECT/chart-test/asserts/char-probe.sh" <<'EOS'
#!/usr/bin/env bash
kubectl config current-context > "$RS_TEST_STATE/child-current" 2>&1
kubectl config get-contexts -o name > "$RS_TEST_STATE/child-contexts" 2>&1
echo "$KUBECONFIG" > "$RS_TEST_STATE/child-kubeconfig"
find "$KUBECONFIG" -perm 600 > "$RS_TEST_STATE/child-mode"
echo "ASSERTION_RESULT: ${RS_STUB_ASSERT_RESULT:-PASS}"
EOS
}

_private_files() { find "$WORK_DIR/tmp" -name 'htm-kubeconfig.*'; }

# The child saw a private file at $1 (a state file), and it is gone now.
_private_file_gone() {
  local seen
  seen="$(cat "$RS_TEST_STATE/$1")"
  [[ $seen == "$WORK_DIR/tmp/htm-kubeconfig."* ]]
  [ ! -e "$seen" ]
  [ -z "$(_private_files)" ]
}

@test "profile run: a child script with a bare kubectl sees only the run context" {
  _write_decoy_kubeconfig
  _write_scenario prof-private kind
  _write_probe_assert
  _run_profile
  [ "$status" -eq 0 ]
  [ "$(cat "$RS_TEST_STATE/child-current")" = "kind-helm-testgrid-matrix-bats-char" ]
  [ "$(cat "$RS_TEST_STATE/child-contexts")" = "kind-helm-testgrid-matrix-bats-char" ]
  # The shared file keeps the user's own current-context.
  [ "$(KUBECONFIG="$WORK_DIR/kubeconfig" "$RS_REAL_KUBECTL" config current-context)" = "decoy-prod" ]
  [ "$(cat "$RS_TEST_STATE/child-kubeconfig")" != "$WORK_DIR/kubeconfig" ]
}

@test "profile run: the preinstall child gets the private kubeconfig too" {
  _write_decoy_kubeconfig
  _write_scenario prof-private-apply kind
  _run_profile
  [ "$status" -eq 0 ]
  [[ "$(cat "$RS_TEST_STATE/apply-kubeconfig")" == "$WORK_DIR/tmp/htm-kubeconfig."* ]]
}

@test "profile run: the private kubeconfig has mode 0600" {
  _write_decoy_kubeconfig
  _write_scenario prof-private-mode kind
  _write_probe_assert
  _run_profile
  [ "$status" -eq 0 ]
  [[ "$(cat "$RS_TEST_STATE/child-mode")" == "$WORK_DIR/tmp/htm-kubeconfig."* ]]
}

@test "profile run: the private kubeconfig is removed after a pass" {
  _write_decoy_kubeconfig
  _write_scenario prof-private-pass kind
  _write_probe_assert
  _run_profile
  [ "$status" -eq 0 ]
  _private_file_gone child-kubeconfig
}

@test "profile run: the private kubeconfig is removed after a failed assert" {
  _write_decoy_kubeconfig
  _write_scenario prof-private-fail kind
  _write_probe_assert
  RS_STUB_ASSERT_RESULT=FAIL _run_profile
  [ "$status" -ne 0 ]
  _private_file_gone child-kubeconfig
}

@test "profile run: the private kubeconfig is removed after a helm failure" {
  _write_decoy_kubeconfig
  _write_scenario prof-private-helm kind
  RS_STUB_HELM_FAIL=1 _run_profile
  [ "$status" -ne 0 ]
  _private_file_gone apply-kubeconfig
}

@test "profile run: the private kubeconfig is removed after SIGTERM" {
  _write_decoy_kubeconfig
  _write_scenario prof-private-term kind
  RS_STUB_APPLY_TERM=1 _run_profile
  [ "$status" -ne 0 ]
  _private_file_gone apply-kubeconfig
}

@test "profile run: no private kubeconfig is left when it cannot be written" {
  _write_scenario prof-private-view kind
  RS_STUB_VIEW_FAIL=1 _run_profile
  [ "$status" -ne 0 ]
  [ "$(yq '.fail_stage' "$(_result_file)")" = "cluster-up" ]
  [[ "$(yq '.fail_msg' "$(_result_file)")" == *"private kubeconfig"* ]]
  [ -z "$(_private_files)" ]
}

@test "profile run: the context lookup names the run context" {
  _write_scenario prof-lookup kind
  _run_profile
  [ "$status" -eq 0 ]
  grep -qx 'kubectl config get-contexts -o name kind-helm-testgrid-matrix-bats-char' "$RS_TEST_STATE/calls.log"
}

@test "profile run: never calls use-context or current-context and leaves the context alone" {
  _write_scenario prof-ctx kind
  _run_profile
  [ "$status" -eq 0 ]
  [ "$(_calls 'use-context')" -eq 0 ]
  [ "$(_calls 'current-context')" -eq 0 ]
  [ "$(cat "$RS_TEST_STATE/kube-context")" = "original-context" ]
  [ "$(_calls '^cluster-up$')" -eq 0 ]
}

@test "profile run: every cluster call names the context" {
  _write_scenario prof-explicit kind
  _run_profile
  [ "$status" -eq 0 ]
  # Calls that need no cluster: the context lookup, the client version.
  bare="$(grep '^kubectl ' "$RS_TEST_STATE/calls.log" \
    | grep -vE '^kubectl (config get-contexts |version --client)' \
    | grep -v '^kubectl config view --minify --flatten --context kind-helm-testgrid-matrix-bats-char$' \
    | grep -v -- '--context kind-helm-testgrid-matrix-bats-char ' || true)"
  [ -z "$bare" ] || { echo "kubectl without context: $bare"; false; }
  bare="$(grep '^helm ' "$RS_TEST_STATE/calls.log" \
    | grep -vE '^helm (version|show|template|repo) ' \
    | grep -v -- '--kube-context kind-helm-testgrid-matrix-bats-char' || true)"
  [ -z "$bare" ] || { echo "helm without context: $bare"; false; }
  grep -q -- '^kubectl --context kind-helm-testgrid-matrix-bats-char create namespace htm-at5-1$' "$RS_TEST_STATE/calls.log"
}

@test "profile run: assertions get the context in env, not through current-context" {
  _write_scenario prof-assert kind
  cat > "$FAKE_PROJECT/chart-test/asserts/char-probe.sh" <<'EOS'
#!/usr/bin/env bash
echo "$KUBE_CONTEXT" > "$RS_TEST_STATE/assert-context"
echo "ASSERTION_RESULT: PASS"
EOS
  _run_profile
  [ "$status" -eq 0 ]
  [ "$(cat "$RS_TEST_STATE/assert-context")" = "kind-helm-testgrid-matrix-bats-char" ]
  [ "$(cat "$RS_TEST_STATE/kube-context")" = "original-context" ]
}

@test "profile run: an unknown context still fails at cluster-up, without a switch" {
  _write_scenario prof-nocontext kind
  RS_STUB_NO_CONTEXT=1 _run_profile
  [ "$status" -ne 0 ]
  [ "$(yq '.fail_stage' "$(_result_file)")" = "cluster-up" ]
  [[ "$(yq '.fail_msg' "$(_result_file)")" == *"unknown kube context 'kind-helm-testgrid-matrix-bats-char'"* ]]
  [ "$(_calls 'use-context')" -eq 0 ]
}

@test "default run: children keep the caller's kubeconfig and no private file is made" {
  _write_decoy_kubeconfig
  _write_scenario prof-default-env kind
  _write_probe_assert
  _run_scenario
  [ "$status" -eq 0 ]
  [ "$(cat "$RS_TEST_STATE/child-kubeconfig")" = "$WORK_DIR/kubeconfig" ]
  [ "$(cat "$RS_TEST_STATE/apply-kubeconfig")" = "$WORK_DIR/kubeconfig" ]
  [ -z "$(_private_files)" ]
}

@test "default run: still pins the context after cluster-up and restores it" {
  _write_scenario prof-default kind
  _run_scenario
  [ "$status" -eq 0 ]
  [ "$(grep -c '^kubectl config use-context' "$RS_TEST_STATE/calls.log")" -eq 2 ]
  [ "$(cat "$RS_TEST_STATE/kube-context")" = "original-context" ]
}
