#!/usr/bin/env bats
# cluster-up-down-mocked.bats — provider branches of cluster-up.sh / cluster-down.sh (bead 5g0)
#
# The scripts run with PATH set to one temp dir. It holds symlinks to jq, dirname
# and grep plus stubs for kind, minikube, k3d, docker, kubectl and sleep. The stubs
# log every call to $LOG and print canned data. Nothing real starts, so the result
# does not depend on which tools the host has.
# yq is absent on purpose: cluster-up.sh then skips the versions.yaml lookup, so
# each test sets K8S_VERSION itself.

setup() {
  bats_require_minimum_version 1.5.0
  command -v jq >/dev/null || skip "jq required"
  SCRIPT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  BASH_CMD="$(command -v bash)"
  [ -x /opt/homebrew/bin/bash ] && BASH_CMD=/opt/homebrew/bin/bash

  BIN="$BATS_TEST_TMPDIR/bin"
  LOG="$BATS_TEST_TMPDIR/calls"
  CTXF="$BATS_TEST_TMPDIR/ctx"
  mkdir "$BIN"
  : > "$LOG"
  echo orig > "$CTXF"
  export LOG CTXF

  export CLUSTER_NAME=helm-testgrid-matrix-bats-mock
  unset CTS_REQUIRE_FRESH CTS_NO_CONTEXT_RESTORE CTS_CNI KIND_CONFIG \
    KIND_EXPERIMENTAL_PROVIDER PROJECT_DIR K8S_VERSION PROVIDER
  export KIND_LIST="" MK_STATUS="" MK_PROFILES='{"valid":[]}' K3D_LIST="[]" CTX_FAIL=""

  for tool in jq dirname grep; do
    ln -s "$(command -v "$tool")" "$BIN/$tool"
  done
  # Write under another name, then rename: a plain symlink would point at the real sleep.
  printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep.new"
  chmod +x "$BIN/sleep.new"
  mv "$BIN/sleep.new" "$BIN/sleep"

  cat > "$BIN/stub" <<'STUB'
#!/bin/sh
cmd="${0##*/} $*"
printf '%s\n' "$cmd" >> "$LOG"
case "$cmd" in
  "kind get clusters") printf '%s\n' $KIND_LIST ;;
  "minikube status -p "*) printf '%s\n' "$MK_STATUS" ;;
  "minikube profile list -o json") printf '%s\n' "$MK_PROFILES" ;;
  "k3d cluster list -o json") printf '%s\n' "$K3D_LIST" ;;
  "kubectl config current-context") read -r c < "$CTXF"; printf '%s\n' "$c" ;;
  "kubectl config use-context "*)
    [ -z "$CTX_FAIL" ] || exit 1
    printf '%s\n' "$3" > "$CTXF" ;;
  "kubectl get nodes") echo "node-1 Ready" ;;
  "kubectl config get-contexts"|"docker info") ;;
  "kind delete cluster "*|"minikube start "*|"minikube delete "*) ;;
  "k3d cluster create "*|"k3d cluster delete "*) ;;
  *) echo "Unexpected call: $cmd" >&2; exit 99 ;;
esac
STUB
  chmod +x "$BIN/stub"
  for tool in kind minikube k3d docker kubectl; do
    ln -s stub "$BIN/$tool"
  done
}

up()   { run env "PATH=$BIN" "$BASH_CMD" "$SCRIPT_DIR/cluster-up.sh"; }
down() { run env "PATH=$BIN" "$BASH_CMD" "$SCRIPT_DIR/cluster-down.sh"; }

# count LINE — how many log lines equal LINE exactly
count() { grep -cFx -- "$1" "$LOG" || true; }

reset_log() { : > "$LOG"; echo orig > "$CTXF"; }

# ---- cluster-down.sh ----

@test "cluster-down kind: deletes the named cluster once and no other" {
  export PROVIDER=kind KIND_LIST="$CLUSTER_NAME other"
  down
  [ "$status" -eq 0 ]
  [ "$(count "kind delete cluster --name $CLUSTER_NAME")" -eq 1 ]
  [ "$(grep -c '^kind delete ' "$LOG" || true)" -eq 1 ]
}

@test "cluster-down kind: cluster absent -> exit 0, no delete call" {
  export PROVIDER=kind KIND_LIST=other
  down
  [ "$status" -eq 0 ]
  [[ "$output" == *"No kind cluster named"* ]]
  [ "$(grep -c '^kind delete ' "$LOG" || true)" -eq 0 ]
}

@test "cluster-down kind: kind not installed -> exit 0" {
  export PROVIDER=kind
  rm "$BIN/kind"
  down
  [ "$status" -eq 0 ]
  [[ "$output" == *"kind not installed; nothing to do"* ]]
}

@test "cluster-down minikube: deletes a listed profile only" {
  export PROVIDER=minikube MK_PROFILES="{\"valid\":[{\"Name\":\"helm-testgrid-matrix-other\"},{\"Name\":\"$CLUSTER_NAME\"}]}"
  down
  [ "$status" -eq 0 ]
  [ "$(count "minikube delete -p $CLUSTER_NAME")" -eq 1 ]

  reset_log
  export MK_PROFILES='{"valid":[{"Name":"helm-testgrid-matrix-other"}]}'
  down
  [ "$status" -eq 0 ]
  [[ "$output" == *"No minikube profile named"* ]]
  [ "$(grep -c '^minikube delete ' "$LOG" || true)" -eq 0 ]
}

@test "cluster-down k3d: deletes a listed cluster only" {
  export PROVIDER=k3d K3D_LIST="[{\"name\":\"helm-testgrid-matrix-other\"},{\"name\":\"$CLUSTER_NAME\"}]"
  down
  [ "$status" -eq 0 ]
  [ "$(count "k3d cluster delete $CLUSTER_NAME")" -eq 1 ]

  reset_log
  export K3D_LIST='[{"name":"helm-testgrid-matrix-other"}]'
  down
  [ "$status" -eq 0 ]
  [[ "$output" == *"No k3d cluster named"* ]]
  [ "$(grep -c '^k3d cluster delete ' "$LOG" || true)" -eq 0 ]
}

@test "cluster-down cloud provider: authored only, no tool called" {
  export PROVIDER=gke
  down
  [ "$status" -eq 0 ]
  [[ "$output" == *"authored only"* ]]
  [ ! -s "$LOG" ]
}

# ---- cluster-up.sh ----

@test "cluster-up kind: kind not installed -> exit 1, no context switch" {
  export PROVIDER=kind
  rm "$BIN/kind"
  up
  [ "$status" -eq 1 ]
  [[ "$output" == *"kind not installed"* ]]
  [ "$(grep -c 'use-context' "$LOG" || true)" -eq 0 ]
}

@test "cluster-up minikube: running profile is reused, not started" {
  export PROVIDER=minikube K8S_VERSION=v1.30.0 MK_STATUS='{"Host":"Running"}'
  up
  [ "$status" -eq 0 ]
  [[ "$output" == *"already running"* ]]
  [ "$(grep -c '^minikube start ' "$LOG" || true)" -eq 0 ]
  [ "$(count "kubectl config use-context $CLUSTER_NAME")" -ge 1 ]
}

@test "cluster-up minikube: stopped profile -> start with wait and pinned version" {
  export PROVIDER=minikube K8S_VERSION=v1.30.0 MK_STATUS='{"Host":"Stopped"}'
  up
  [ "$status" -eq 0 ]
  [ "$(count "minikube start -p $CLUSTER_NAME --wait=all --wait-timeout=180s --kubernetes-version=v1.30.0")" -eq 1 ]
}

@test "cluster-up k3d: listed cluster is reused, missing one is created with a pinned image" {
  export PROVIDER=k3d K8S_VERSION=v1.30.0 K3D_LIST="[{\"name\":\"helm-testgrid-matrix-other\"},{\"name\":\"$CLUSTER_NAME\"}]"
  up
  [ "$status" -eq 0 ]
  [ "$(grep -c '^k3d cluster create ' "$LOG" || true)" -eq 0 ]
  [ "$(count "kubectl config use-context k3d-$CLUSTER_NAME")" -ge 1 ]

  reset_log
  export K3D_LIST='[{"name":"helm-testgrid-matrix-other"}]'
  up
  [ "$status" -eq 0 ]
  [ "$(count "k3d cluster create $CLUSTER_NAME --wait --image rancher/k3s:v1.30.0-k3s1")" -eq 1 ]
}

@test "cluster-up: context switch never succeeds -> 5 attempts then exit 1" {
  export PROVIDER=kind KIND_LIST="$CLUSTER_NAME" CTX_FAIL=1
  up
  [ "$status" -eq 1 ]
  [[ "$output" == *"unable to switch to kube context 'kind-$CLUSTER_NAME' after 5 attempts"* ]]
  [ "$(count "kubectl config use-context kind-$CLUSTER_NAME")" -eq 5 ]
  [ "$(count "kubectl get nodes")" -eq 0 ]
}

@test "cluster-up: caller context is restored unless CTS_NO_CONTEXT_RESTORE=1" {
  export PROVIDER=kind KIND_LIST="$CLUSTER_NAME"
  up
  [ "$status" -eq 0 ]
  [ "$(grep 'use-context' "$LOG" | tail -n 1)" = "kubectl config use-context orig" ]
  [ "$(cat "$CTXF")" = orig ]

  reset_log
  export CTS_NO_CONTEXT_RESTORE=1
  up
  [ "$status" -eq 0 ]
  [[ "$output" == *"context restore deferred to caller"* ]]
  [ "$(grep 'use-context' "$LOG" | tail -n 1)" = "kubectl config use-context kind-$CLUSTER_NAME" ]
  [ "$(cat "$CTXF")" = "kind-$CLUSTER_NAME" ]
}

@test "cluster-up cloud provider: authored only, no cluster tool called" {
  export PROVIDER=eks
  up
  [ "$status" -eq 0 ]
  [[ "$output" == *"authored only"* ]]
  # The script reads the caller context before the provider switch; nothing else may run.
  [ -z "$(grep -vFx 'kubectl config current-context' "$LOG")" ]
}
