#!/usr/bin/env bats

setup() {
  bats_require_minimum_version 1.5.0
  UP="$BATS_TEST_DIRNAME/../cluster-up.sh"
  export CLUSTER_NAME=helm-testgrid-matrix-fresh-test PROVIDER=kind
  export KIND_EXPERIMENTAL_PROVIDER=docker K8S_VERSION=v1.30.0
  unset CTS_REQUIRE_FRESH CTS_NO_CONTEXT_RESTORE CTS_CNI KIND_CONFIG
  export LOG="$BATS_TEST_TMPDIR/calls" EXISTING="" FAIL_NODES=0
  export PATH="$BATS_TEST_TMPDIR:$PATH"
  cat > "$BATS_TEST_TMPDIR/stub" <<'STUB'
#!/usr/bin/env bash
set -eu
cmd="${0##*/} $*"
echo "$cmd" >> "$LOG"
case "$cmd" in
  "docker info"|"kubectl config use-context "*|"kind delete cluster "*) ;;
  "kubectl config current-context") echo original ;;
  "kind get clusters") echo "$EXISTING" ;;
  "kind create cluster "*)
    # Match kind's refusal to create a second cluster with the same name.
    if [[ "$EXISTING" == "$CLUSTER_NAME" ]]; then exit 17; fi ;;
  "kubectl get nodes")
    if [[ "$FAIL_NODES" == 1 ]]; then exit 18; fi ;;
  *) echo "Unexpected call: $cmd" >&2; exit 99 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/stub"
  for tool in kind docker kubectl; do
    ln -s stub "$BATS_TEST_TMPDIR/$tool"
  done
}

@test "cluster-up: default mode reuses an existing kind cluster" {
  run -0 env EXISTING="$CLUSTER_NAME" bash "$UP"
  grep -Fx 'kind get clusters' "$LOG"
  grep -Fx "kubectl config use-context kind-$CLUSTER_NAME" "$LOG"
  grep -Fx 'kubectl get nodes' "$LOG"
  run -1 grep -E '^kind (create|delete) ' "$LOG"
}

@test "cluster-up: a failed fresh create leaves the existing cluster untouched" {
  run -17 env CTS_REQUIRE_FRESH=1 EXISTING="$CLUSTER_NAME" bash "$UP"
  grep -F "kind create cluster --name $CLUSTER_NAME " "$LOG"
  run -1 grep -E '^kind delete |^kubectl get nodes' "$LOG"
}

@test "cluster-up: a node query failure deletes only the newly created cluster once" {
  run -18 env CTS_REQUIRE_FRESH=1 FAIL_NODES=1 bash "$UP"
  run -0 grep -E '^kind (create|delete) |^kubectl get nodes$' "$LOG"
  [ "${#lines[@]}" -eq 3 ]
  [[ "${lines[0]}" == "kind create cluster --name $CLUSTER_NAME "* ]]
  [ "${lines[1]}" = "kubectl get nodes" ]
  [ "${lines[2]}" = "kind delete cluster --name $CLUSTER_NAME" ]
}
