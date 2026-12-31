# own-clusters.bash — teardown helper for bats tests that create real kind clusters.
# Source with: load own-clusters
#
# A test calls own_cluster before it creates a cluster. teardown() calls
# delete_own_clusters. Only names recorded by the running test are deleted, so
# a skipped test deletes nothing and a developer's (or another run's) clusters
# survive. Never list or sweep clusters by prefix in a test.

# own_cluster <suffix>: print a cluster name that is unique to this bats run and
# record it. Cluster-up replaces a cluster of the same name, so a fixed name could
# destroy a foreign cluster.
own_cluster() {
  local name="helm-testgrid-matrix-t$$-$1"
  printf '%s\n' "$name" >> "$BATS_TEST_TMPDIR/own-clusters"
  printf '%s\n' "$name"
}

delete_own_clusters() {
  local list="$BATS_TEST_TMPDIR/own-clusters" name
  [ -f "$list" ] || return 0
  while IFS= read -r name; do
    [ -z "$name" ] || kind delete cluster --name "$name" 2>/dev/null || true
  done < "$list"
}
