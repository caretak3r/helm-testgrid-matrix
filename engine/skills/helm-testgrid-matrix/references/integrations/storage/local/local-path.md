# Local persistent storage on kind

## What

Use a disposable, single-node kind cluster to test a StatefulSet. The sample
chart mounts a volume named `data` at `/data` in each `store` container.
The readiness probe checks write access. Each behavioral check must read a
fresh marker before it can report L3. The `live` tier indicates that the
scenario targets kind. It does not record a successful run.

## When

The chart scanner emits `persistent-storage` for a PersistentVolumeClaim
(PVC) template or a StatefulSet with `volumeClaimTemplates`. Use this
primer to check Pod replacement, two writers on one node, or snapshot
recovery. Use the provider-specific CSI primers for portable disks,
multi-node file systems and cloud snapshots.

## Variants

| Scenario ID | Storage | Expected observation |
|---|---|---|
| `storage-local-path-restart` | kind `standard` class, one ReadWriteOnce claim per ordinal | Pod 0 becomes Ready before Pod 1 starts. A replacement Pod 0 reads the original bytes from the same PVC and PV. |
| `storage-local-path-rwx` | Static ReadWriteMany (RWX) volume on the kind node | Two distinct Pods mount the same claim. Each reads the other Pod's write. |
| `storage-local-path-snapshot` | CSI host-path driver and v1 snapshot API | A new claim restores the old bytes after the source changes. |

## How

From the repository root, use Bash 4 or later and a fresh cluster name per
run. The first two cases are in the nightly suite. To run each separately
with teardown on success, use these commands.

```bash
export PROJECT_DIR="$PWD/examples/sample-product-chart"
scenarios="$PROJECT_DIR/chart-test/scenarios/storage"
for variant in restart rwx; do
  cluster="helm-testgrid-matrix-storage-$variant-$$"
  CLUSTER_NAME="$cluster" KUBE_CONTEXT="kind-$cluster" KEEP_CLUSTER=0 \
    bash engine/scripts/run-scenario.sh "$scenarios/storage-local-path-$variant.yaml" || exit 1
done
```

The sample release is `sample`. The restart case uses
`data-sample-0` and `data-sample-1`. The RWX case sets
`existingClaim=shared` and pre-binds its PV to `storage-rwx/shared`.
The directory is inside the kind node. Use no host bind mount for it.
The PV has a Retain policy. Delete the disposable cluster after use.

## Snapshot prerequisites

The default local-path provisioner does not implement CSI snapshots.
Run the snapshot case separately on a prepared kind cluster. The scenario
installs its StorageClass and VolumeSnapshotClass. It requires the
snapshot CRDs, controller and CSI driver to be present first.

Use reviewed local manifests from [external-snapshotter](https://github.com/kubernetes-csi/external-snapshotter)
and [csi-driver-host-path](https://github.com/kubernetes-csi/csi-driver-host-path).
Set `SNAPSHOT_CRDS`, `SNAPSHOT_CONTROLLER` and `HOSTPATH_DRIVER` to the
respective manifest bundles. Include RBAC, the CSI provisioner and the
CSI snapshotter sidecar. Use versions compatible with the test node.

```bash
export PROJECT_DIR="$PWD/examples/sample-product-chart"
export CLUSTER_NAME="helm-testgrid-matrix-snapshot-$$"
export KUBE_CONTEXT="kind-$CLUSTER_NAME"
kind create cluster --name "$CLUSTER_NAME" --image kindest/node:v1.36.1 --wait 3m
storage_kubectl() { kubectl --context "$KUBE_CONTEXT" "$@"; }
storage_kubectl apply -f "${SNAPSHOT_CRDS:?}"
storage_kubectl wait --for=condition=Established --timeout=90s \
  crd/volumesnapshots.snapshot.storage.k8s.io \
  crd/volumesnapshotclasses.snapshot.storage.k8s.io \
  crd/volumesnapshotcontents.snapshot.storage.k8s.io
storage_kubectl apply -f "${SNAPSHOT_CONTROLLER:?}"
storage_kubectl apply -f "${HOSTPATH_DRIVER:?}"
storage_kubectl get csidriver hostpath.csi.k8s.io
storage_kubectl get pods -A
```

Wait for the controller and driver Pods to become Ready. Reuse that
cluster for the following run. The dispatcher creates fresh clusters
with `--run`, so it cannot supply this prerequisite.

```bash
KEEP_CLUSTER=0 bash engine/scripts/run-scenario.sh \
  "$PROJECT_DIR/chart-test/scenarios/storage/storage-local-path-snapshot.yaml"
```

## Assertions

1. Check Pod readiness and the rendered volume mount with `pods-ready`
   and `volume-mounts-present`.
2. Check the live Pod, mounted claim and binding. For restart, compare
   the Ready transition of ordinal 0 with the creation time of ordinal 1.
   Delete only ordinal 0. Require a new Pod UID and unchanged PVC UID and PV.
3. For RWX, require the access mode on both the request and binding.
   Exchange two different markers on the same node.
4. For snapshot recovery, wait for `readyToUse` before changing the source.
   Start the reader before checking the restored binding because the class
   uses `WaitForFirstConsumer`. Read the snapshot marker on a different PV.
   The probe removes the reader, restored PVC and snapshot in that order.

## Known gotchas

Use a fresh namespace for the first rollout. A restart can change the Ready
timestamp. The single-node RWX fixture cannot prove cross-node consistency.
The snapshot check tests file contents after a sync. It gives no guarantee
of database transaction consistency. A missing snapshot API or driver is a
setup failure. The probe must never report a pass for that case.
