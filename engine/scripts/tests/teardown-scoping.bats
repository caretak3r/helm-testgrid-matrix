#!/usr/bin/env bats
# teardown-scoping.bats — bats teardowns delete only the clusters their own test
# created (bead skr). A prefix sweep in a teardown killed a live foreign cluster
# when `bats -r engine/scripts/tests` ran on a developer host.
#
# Hermetic: kind, minikube and docker are PATH stubs that log every call. The
# stub kind reports two foreign project-prefixed clusters. No real cluster is used.

load own-clusters

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  BIN="$BATS_TEST_TMPDIR/bin"
  export LOG="$BATS_TEST_TMPDIR/calls.log"
  mkdir -p "$BIN"
  : > "$LOG"
  for tool in kind minikube docker; do
    cat > "$BIN/$tool" <<'EOF'
#!/usr/bin/env bash
call="$(basename "$0") $*"
echo "$call" >> "$LOG"
if [ "$call" = "kind get clusters" ]; then
  printf 'helm-testgrid-matrix-foreign\nchart-test-swarm-foreign\n'
fi
exit 0
EOF
    chmod +x "$BIN/$tool"
  done
  PATH="$BIN:$PATH"
}

# A skipped real-cluster test must not even look at the host clusters.
_run_file_with_stubs() {
  run env -u CTS_BATS_REAL_CLUSTERS bats "$TESTS_DIR/$1" "${@:2}"
  echo "$output"
  [ "$status" -eq 0 ]
  [ ! -s "$LOG" ] || { echo "host tools were called:"; cat "$LOG"; return 1; }
}

@test "own_cluster names are project-prefixed and run-unique" {
  name="$(own_cluster x)"
  [[ "$name" == helm-testgrid-matrix-t$$-x ]]
  . "$TESTS_DIR/../lib/prefix-check.sh"
  cts_check_cluster_name "$name"
}

@test "delete_own_clusters deletes exactly the recorded names and lists nothing" {
  a="$(own_cluster a)"
  b="$(own_cluster b)"
  delete_own_clusters
  run cat "$LOG"
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "kind delete cluster --name $a" ]
  [ "${lines[1]}" = "kind delete cluster --name $b" ]
}

@test "delete_own_clusters does no work when the test recorded no cluster" {
  delete_own_clusters
  [ ! -s "$LOG" ]
}

@test "delete_own_clusters keeps going when one delete fails" {
  printf '#!/usr/bin/env bash\necho "$*" >> "$LOG"\ncase "$*" in *-first) exit 1 ;; esac\n' > "$BIN/kind"
  own_cluster first > /dev/null
  second="$(own_cluster second)"
  delete_own_clusters
  grep -Fx "delete cluster --name $second" "$LOG"
}

@test "apply-scenario-product-replay.bats teardown never touches foreign clusters" {
  _run_file_with_stubs apply-scenario-product-replay.bats
}

@test "artifact-bundle-replay.bats teardown never touches foreign clusters" {
  _run_file_with_stubs artifact-bundle-replay.bats
}

@test "envoy-crd.bats teardown never touches foreign clusters" {
  _run_file_with_stubs envoy-crd.bats
}

@test "artifact-contract.bats teardown never touches foreign clusters" {
  _run_file_with_stubs artifact-contract.bats --filter 'minimal.yaml has no product.values'
}
