#!/usr/bin/env bash
# Consumer smoke-script for the sample local-path StatefulSet.
set -euo pipefail

fail() { echo "FAIL: $*" >&2; exit 1; }
kc() { kubectl --context "${KUBE_CONTEXT:?}" -n "${NAMESPACE:?}" "$@"; }

# Check the actual Pod -> volume -> claim link before touching its files.
pod() {
  kc get pod "$1" -o json | jq -ce --arg pod "$1" --arg claim "$2" --arg release "$RELEASE" '
    select(.metadata.name == $pod and .metadata.deletionTimestamp == null and
      (.metadata.uid | length > 0) and (.spec.nodeName | length > 0)) |
    select($pod == "reader" or any(.metadata.ownerReferences[]?;
      .kind == "StatefulSet" and .controller and .name == $release)) |
    select(any(.spec.volumes[]; .name == "data" and .persistentVolumeClaim.claimName == $claim)) |
    select(any(.spec.containers[]; .name == "store" and
      any(.volumeMounts[]; .name == "data" and .mountPath == "/data"))) |
    (.status.conditions[] | select(.type == "Ready" and .status == "True")) as $ready |
    {uid:.metadata.uid, node:.spec.nodeName, created:.metadata.creationTimestamp,
     ready:$ready.lastTransitionTime}
  ' || fail "$1 is not Ready with claim $2 mounted at /data"
}

binding() {
  kc get pvc "$1" -o json | jq -ce --arg mode "${2:-ReadWriteOnce}" '
    select(.status.phase == "Bound" and .metadata.deletionTimestamp == null and
      (.metadata.uid | length > 0) and (.spec.volumeName | length > 0) and
      (.spec.accessModes | index($mode)) and (.status.accessModes | index($mode))) |
    {uid:.metadata.uid, pv:.spec.volumeName}
  ' || fail "$1 has no matching bound volume"
}

write_marker() {
  kc exec "$1" -c store -- sh -c 'printf %s "$1" > /data/marker && sync' sh "$2" ||
    fail "cannot write marker in $1"
}

read_marker() {
  local actual
  actual=$(kc exec "$1" -c store -- cat /data/marker) || fail "cannot read marker in $1"
  [ "$actual" = "$2" ] || fail "unexpected data in $1"
}

# Only remove objects that this invocation successfully created.
created=()
create_fixture() {
  local resource
  resource=$(kc create -f "$PROJECT_DIR/chart-test/fixtures/storage/local-path/$1.yaml" -o name) ||
    fail "cannot create $1"
  created=("$resource" "${created[@]}")
}

cleanup() {
  local resource rc=0
  for resource in "${created[@]}"; do
    kc delete "$resource" --ignore-not-found --timeout=90s || rc=1
  done
  created=()
  [ "$rc" = 0 ] || fail "cannot remove all restore resources"
}

first="$RELEASE-0"
second="$RELEASE-1"
claim="data-$first"
marker="storage-$$-$RANDOM-$RANDOM"

case "${ASSERT_NAME:?}" in
  pvc-restart)
    before=$(pod "$first" "$claim")
    next=$(pod "$second" "data-$second")
    jq -en --argjson a "$before" --argjson b "$next" '
      ($a.ready | fromdateiso8601) <= ($b.created | fromdateiso8601)
    ' >/dev/null || fail "$second was created before $first became Ready"
    original=$(binding "$claim")
    peer=$(binding "data-$second")
    [ "$(jq -r .pv <<< "$original")" != "$(jq -r .pv <<< "$peer")" ] ||
      fail "expected a distinct volume per ordinal"
    write_marker "$first" "$marker"
    kc delete pod "$first" --wait=true --timeout=90s || fail "cannot delete $first"
    kc wait --for=create "pod/$first" --timeout=120s || fail "$first was not recreated"
    kc wait --for=condition=Ready "pod/$first" --timeout=180s || fail "$first did not recover"
    after=$(pod "$first" "$claim")
    [ "$(jq -r .uid <<< "$before")" != "$(jq -r .uid <<< "$after")" ] ||
      fail "$first still has the original UID"
    [ "$(binding "$claim")" = "$original" ] || fail "PVC or PV changed during restart"
    read_marker "$first" "$marker"
    echo "PASS: ordered startup and data retained across replacement of $first" ;;
  pvc-rwx)
    binding shared ReadWriteMany >/dev/null
    a=$(pod "$first" shared)
    b=$(pod "$second" shared)
    jq -en --argjson a "$a" --argjson b "$b" '$a.uid != $b.uid and $a.node == $b.node' >/dev/null ||
      fail "expected two Pods on the same kind node"
    write_marker "$first" "$marker"
    read_marker "$second" "$marker"
    write_marker "$second" "$marker-peer"
    read_marker "$first" "$marker-peer"
    echo "PASS: both Pods read each other's writes on the shared single-node RWX claim" ;;
  pvc-snapshot)
    pod "$first" "$claim" >/dev/null
    original=$(binding "$claim")
    write_marker "$first" "$marker"
    trap cleanup EXIT
    create_fixture snapshot
    kc wait '--for=jsonpath={.status.readyToUse}=true' volumesnapshot/backup --timeout=180s ||
      fail "snapshot did not become ready"
    write_marker "$first" "$marker-new"
    read_marker "$first" "$marker-new"
    create_fixture restore
    # WaitForFirstConsumer needs a scheduled reader before the claim can bind.
    create_fixture reader
    kc wait --for=condition=Ready pod/reader --timeout=180s || fail "reader did not become Ready"
    pod reader restored >/dev/null
    restored=$(binding restored)
    [ "$(jq -r .pv <<< "$restored")" != "$(jq -r .pv <<< "$original")" ] ||
      fail "restore reused source PV"
    read_marker reader "$marker"
    cleanup
    trap - EXIT
    echo "PASS: restored the pre-change marker on a separate PV" ;;
  *) fail "unknown storage check $ASSERT_NAME" ;;
esac
echo "ASSERTION_DEPTH: L3"
