# GKE Autopilot simulator

Use this optional Kyverno v1.13.x pack for Linux workloads in the
`sample-autopilot` namespace. All three ClusterPolicies use `Enforce`.
They check a strict general-purpose profile before a chart goes to GKE.

- `gke-autopilot-pss.yaml` applies [Restricted Pod Security v1.30](https://kubernetes.io/docs/concepts/security/pod-security-standards/#restricted).
  It forbids hostPath, hostNetwork, privileged containers and SYS_ADMIN.
  It requires non-root execution, seccomp, no privilege escalation and a drop of ALL capabilities.
- `gke-autopilot-resources.yaml` requires positive CPU, memory and ephemeral-storage
  requests with equal limits for each application and init container.
- `gke-autopilot-bounds.yaml` checks the sum of application requests for 1 to
  6.5 GiB of memory per vCPU. It adds application and init storage requests
  and requires a total of 10 MiB to 10 GiB, inclusive.

The simulator rejects differences instead of changing a Pod.
[GKE](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-resource-requests)
can supply defaults, adjust requests or allow CPU and memory bursts.
[Autopilot security](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-security)
also permits some workloads that fail Restricted, including root containers.
This profile does not model hardware exceptions, scheduling or all compute class limits.

## Check the sample offline

Run from the repository root. Use the [matching Kyverno CLI](../README.md).
The sample Deployment omits its namespace. Set the namespace on its Pod
template so the policies match. Confirm that all three checks pass and none skip.

```bash
set -o pipefail
pack=engine/policies/kyverno/gke-autopilot
project=examples/sample-product-chart
values="$project/chart-test/fixtures/cloud-native/gke/autopilot-values.yaml"
helm template sample "$project/chart" -n sample-autopilot -f "$values" |
  yq 'select(.kind == "Deployment") | .spec.template | .apiVersion = "v1" | .kind = "Pod" | .metadata.name = "sample" | .metadata.namespace = "sample-autopilot"' |
  kyverno apply "$pack" --resource -
```

## Check admission on an isolated kind cluster

Install [Kyverno chart 3.3.0](../README.md#admission) and wait for its controllers.
Use only this pack for the check. With the variables above, run the following
commands on a fresh test cluster.

```bash
kubectl create namespace sample-autopilot
kubectl apply -f "$pack/"
kubectl wait --for=condition=Ready --timeout=120s -f "$pack/"
helm install sample "$project/chart" -n sample-autopilot -f "$values" --wait
kubectl get pods -n sample-autopilot -l app=sample
```

For a negative control, set both ephemeral-storage fields to `11Gi` in a
copy of the values. Submit the changed Pod with a new name using
`kubectl create --dry-run=server`. Require a denial from
`gke-autopilot-bounds`. A render or a local CLI result cannot prove admission.
Keep these checks separate from the authored-only GKE scenario.
