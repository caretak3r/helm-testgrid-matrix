#!/usr/bin/env bats
# Isolate all kubectl calls. The stub uses the real snapshot and restore fixtures.
setup() {
  set -o pipefail
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SKILL="$ENGINE/skills/helm-testgrid-matrix"
  [ -d "$SKILL" ] || SKILL="$(cd "$ENGINE/.." && pwd)"
  PROJECT_DIR="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT_DIR" ] || PROJECT_DIR="$SKILL/../../../examples/sample-product-chart"
  export PROJECT_DIR KUBE_CONTEXT=kind-storage
  SCENARIOS="$PROJECT_DIR/chart-test/scenarios/storage"
  export STATE="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_TMPDIR:$PATH"
  printf '#!/bin/sh\nexit 0\n' > "$STATE/sync"
  chmod +x "$STATE/sync"
  cat > "$STATE/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
[ "$1 $2 $3 $4" = "--context kind-storage -n $NAMESPACE" ] || exit 90
shift 4
echo "$*" >> "$STATE/calls"
fault=${FAULT:-}
case "$*" in
  "get pod "*" -o json")
    pod=$3 uid=$3 claim=data-$3 ready=01 node=node owner=sample
    if [ "$pod" = sample-1 ]; then
      ready=05
      if [ "$fault" = another-node ]; then node=other; fi
    fi
    if [ "$pod" = sample-0 ] && [ -f "$STATE/deleted" ] && [ "$fault" != same-pod ]; then
      uid=new
    fi
    if [ "$fault" = unordered ] && [ "$pod" = sample-0 ]; then ready=04; fi
    if [ "$fault" = foreign ]; then owner=other; fi
    if [ "$ASSERT_NAME" = pvc-rwx ]; then claim=shared; fi
    if [ "$pod" = reader ]; then
      claim=$(yq '.spec.volumes[0].persistentVolumeClaim.claimName' "$STATE/Pod")
    fi
    if [ "$fault" = wrong-claim ]; then claim=other; fi
    jq -n --arg pod "$pod" --arg uid "$uid" --arg claim "$claim" --arg time "$ready" \
      --arg node "$node" --arg owner "$owner" '
      {metadata:{name:$pod,uid:$uid,creationTimestamp:(if $pod=="sample-1" then
        "2026-01-01T00:00:03Z" else "2026-01-01T00:00:00Z" end),
        ownerReferences:[{kind:"StatefulSet",name:$owner,controller:true}]},
       spec:{nodeName:$node,volumes:[{name:"data",persistentVolumeClaim:{claimName:$claim}}],
         containers:[{name:"store",volumeMounts:[{name:"data",mountPath:"/data"}]}]},
       status:{conditions:[{type:"Ready",status:"True",lastTransitionTime:("2026-01-01T00:00:"+$time+"Z")}]}}'
    ;;
  "get pvc "*" -o json")
    name=$3 uid=$3 pv=pv-$3 mode=ReadWriteOnce phase=Bound
    if [ "$name" = shared ] && [ "$fault" != rwo ]; then mode=ReadWriteMany; fi
    if [ "$fault" = pending ]; then phase=Pending; fi
    if [ "$fault" = rebound ] && [ -f "$STATE/deleted" ]; then uid=replaced; fi
    if [ "$fault" = same-pv ] && [ "$name" = restored ]; then pv="pv-data-sample-0"; fi
    jq -n --arg id "$uid" --arg pv "$pv" --arg mode "$mode" --arg phase "$phase" '
      {metadata:{uid:$id},spec:{volumeName:$pv,accessModes:[$mode]},
       status:{phase:$phase,accessModes:[$mode]}}' ;;
  "exec "*)
    pod=$2
    [ "$3 $4 $5" = "-c store --" ] || exit 91
    shift 5
    path="$STATE/data"
    if [ "$pod" = reader ] && [ "$fault" != latest ]; then path="$STATE/backup"; fi
    if [ "$fault" = split ] && [ "$pod" = sample-1 ]; then path="$STATE/split"; fi
    mkdir -p "$path"
    # Exercise the actual in-container commands on temporary files.
    args=()
    for arg in "$@"; do args+=("${arg//\/data\//$path/}"); done
    "${args[@]}" ;;
  "delete pod sample-0 "*)
    touch "$STATE/deleted"
    if [ "$fault" = lost ]; then mv -f "$STATE/data" "$STATE/lost"; fi ;;
  "wait --for=create pod/sample-0 "*|"wait --for=condition=Ready pod/"*) ;;
  "create -f "*)
    kind=$(yq .kind "$3")
    if [ "$kind" = VolumeSnapshot ] && [ "$fault" = collision ]; then exit 1; fi
    if [ "$kind" = Pod ] && [ "$fault" = reader-exists ]; then exit 1; fi
    cp -f "$3" "$STATE/$kind"
    echo "$kind/$(yq .metadata.name "$3")" ;;
  "wait --for=jsonpath={.status.readyToUse}=true volumesnapshot/backup "*)
    [ "$fault" != timeout ] || exit 1
    cp -R "$STATE/data" "$STATE/backup" ;;
  "delete "*)
    echo "$2" >> "$STATE/cleanup" ;;
  *) echo "unexpected $*" >&2; exit 99 ;;
esac
STUB
  chmod +x "$STATE/kubectl"
}

scenario() {
  SCENARIO="$SCENARIOS/storage-local-path-$1.yaml"
  [ -f "$SCENARIO" ] || return 1
  NAMESPACE=$(yq .product.namespace "$SCENARIO")
  RELEASE=$(yq .product.release "$SCENARIO")
  ASSERT_NAME=$(yq '.asserts[-1].name' "$SCENARIO")
  export NAMESPACE RELEASE ASSERT_NAME
}

probe() {
  scenario "$1" || return 1
  STATE=$(mktemp -d "$BATS_TEST_TMPDIR/probe.XXXXXX")
  run env FAULT="${2:-}" bash "$ENGINE/asserts/smoke-script.sh" "$SCENARIO" "$(yq '.asserts | length - 1' "$SCENARIO")"
}

reject() {
  probe "$@" || return 1
  [ "$status" -eq 1 ] && [[ "$output" == *"FAIL:"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
}

@test "PVC and claim templates select the local live primer and preserve three authored-only providers" {
  [ -s "$SKILL/references/integrations/storage/local/local-path.md" ]
  mkdir -p "$STATE/chart/templates"
  printf 'name: demo\nversion: 0.1.0\n' > "$STATE/chart/Chart.yaml"
  echo 'kind: PersistentVolumeClaim' > "$STATE/chart/templates/claim.yaml"
  for chart in "$STATE/chart" "$PROJECT_DIR/integration-charts/local-path"; do
    run bash "$SKILL/scripts/scan-chart.sh" "$chart"
    [ "$status" -eq 0 ]
    jq -e '[.integrations[] | select(.signals | index("persistent-storage"))] |
      [ .[] | select(.tier=="live").primer ] == ["storage/local/local-path"] and
      [ .[] | select(.tier=="authored-only").primer ] ==
      ["storage/csi/aws-ebs-csi","storage/csi/azure-disk-file-csi","storage/csi/gcp-pd-csi"]' <<< "$output"
  done
}

@test "all three live scenarios render real ordered StatefulSets with matching data mounts" {
  for variant in restart rwx snapshot; do
    scenario "$variant"
    yq -e '.cluster.provider == "kind" and .tier == "live" and .category == "storage" and
      .integration == "local-path" and .asserts[1].type == "volume-mounts-present" and
      .asserts[-1].type == "smoke-script"' "$SCENARIO"
    [ "$ASSERT_NAME" = "pvc-$variant" ]
    run bash "$ENGINE/asserts/volume-mounts-present.sh" "$SCENARIO" 1
    [ "$status" -eq 0 ]
    args=()
    while read -r arg; do args+=(--set "$arg"); done < <(yq '.product.set // {} | to_entries | .[] | .key + "=" + (.value | tostring)' "$SCENARIO")
    helm template "$RELEASE" "$PROJECT_DIR/$(yq .product.chart "$SCENARIO")" "${args[@]}" |
      yq 'select(.kind == "StatefulSet") | .spec' > "$STATE/sts"
    yq -e '.podManagementPolicy == "OrderedReady" and .template.spec.containers[0].volumeMounts[0].mountPath == "/data"' "$STATE/sts"
    case "$variant" in
      restart) yq -e '.replicas == 2 and .volumeClaimTemplates[0].spec.storageClassName == "standard"' "$STATE/sts" ;;
      rwx) yq -e '.replicas == 2 and .template.spec.volumes[0].persistentVolumeClaim.claimName == "shared" and .volumeClaimTemplates == null' "$STATE/sts" ;;
      snapshot) yq -e '.replicas == 1 and .volumeClaimTemplates[0].spec.storageClassName == "htm-hostpath"' "$STATE/sts" ;;
    esac
  done
}

@test "ordered restart requires a new Ready Pod with its original bound PVC and data" {
  probe restart
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L3"* ]]
  grep -q '^delete pod sample-0 ' "$STATE/calls"
  grep -q '^wait --for=create pod/sample-0 ' "$STATE/calls"
  grep -q '^wait --for=condition=Ready pod/sample-0 ' "$STATE/calls"
}

@test "out-of-order creation and incorrect or pending claims fail before deletion" {
  for fault in unordered wrong-claim foreign pending; do
    reject restart "$fault"
    [ ! -f "$STATE/deleted" ]
  done
}

@test "restart rejects a stale Pod, a replacement PVC and data loss" {
  for fault in same-pod rebound lost; do
    reject restart "$fault"
    [ -f "$STATE/deleted" ]
  done
}

@test "two replicas read each other's writes on the same RWX claim" {
  scenario rwx
  manifest="$PROJECT_DIR/$(yq '.cluster.preinstall[0].path' "$SCENARIO")"
  yq -e 'select(.kind == "PersistentVolume") | .metadata.name == "htm-kind-shared" and
    .spec.claimRef.namespace == strenv(NAMESPACE) and .spec.claimRef.name == "shared" and
    .spec.accessModes[0] == "ReadWriteMany" and .spec.hostPath.type == "DirectoryOrCreate"' "$manifest"
  yq -e 'select(.kind == "PersistentVolumeClaim") | .metadata.name == "shared" and .spec.accessModes[0] == "ReadWriteMany"' "$manifest"
  probe rwx
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L3"* ]]
  for pod in sample-0 sample-1; do
    grep -q "^exec $pod -c store -- sh " "$STATE/calls"
    grep -q "^exec $pod -c store -- cat " "$STATE/calls"
  done
}

@test "RWO, separate nodes and separate filesystems cannot satisfy the RWX probe" {
  reject rwx rwo
  reject rwx another-node
  reject rwx split
}

@test "the opt-in CSI classes use the same driver and support a delayed reader" {
  scenario snapshot
  yq -e '(.tags | length) == 1 and .tags[0] == "storage-snapshot"' "$SCENARIO"
  manifest="$PROJECT_DIR/$(yq '.cluster.preinstall[-1].path' "$SCENARIO")"
  yq -e 'select(.kind == "StorageClass") | .metadata.name == "htm-hostpath" and
    .provisioner == "hostpath.csi.k8s.io" and .volumeBindingMode == "WaitForFirstConsumer"' "$manifest"
  yq -e 'select(.kind == "VolumeSnapshotClass") | .metadata.name == "htm-hostpath" and
    .driver == "hostpath.csi.k8s.io" and .deletionPolicy == "Delete"' "$manifest"
}

@test "the snapshot CRDs, controller and driver come from tagged URLs before the classes" {
  scenario snapshot
  yq -e '[.cluster.preinstall[].path | select(test("^https://"))] | length > 0' "$SCENARIO"
  yq -e '[.cluster.preinstall[].path | select(test("^https://")) | select(test("/v[0-9]+\\.[0-9]+\\.[0-9]+/") | not)] | length == 0' "$SCENARIO"
  yq -e '.cluster.preinstall[-1].path | test("fixtures/storage/local-path/classes.yaml$")' "$SCENARIO"
}

@test "snapshot restores the earlier bytes to a different PV and releases temporary objects in order" {
  probe snapshot
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L3"* ]]
  yq -e '.spec.source.persistentVolumeClaimName == "data-sample-0" and .spec.volumeSnapshotClassName == "htm-hostpath"' "$STATE/VolumeSnapshot"
  yq -e '.spec.dataSource.kind == "VolumeSnapshot" and .spec.dataSource.name == "backup" and .spec.storageClassName == "htm-hostpath"' "$STATE/PersistentVolumeClaim"
  [ "$(cat "$STATE/cleanup")" = $'Pod/reader\nPersistentVolumeClaim/restored\nVolumeSnapshot/backup' ]
  [ "$(cat "$STATE/data/marker")" != "$(cat "$STATE/backup/marker")" ]
}

@test "an unready snapshot stops restore and cleanup leaves pre-existing snapshots alone" {
  reject snapshot collision
  [ ! -f "$STATE/cleanup" ]
  reject snapshot timeout
  [ "$(cat "$STATE/cleanup")" = "VolumeSnapshot/backup" ]
  [ ! -f "$STATE/PersistentVolumeClaim" ]
  reject snapshot reader-exists
  [ "$(cat "$STATE/cleanup")" = $'PersistentVolumeClaim/restored\nVolumeSnapshot/backup' ]
}

@test "a restore cannot pass with the source PV or post-snapshot data" {
  reject snapshot same-pv
  reject snapshot latest
}
