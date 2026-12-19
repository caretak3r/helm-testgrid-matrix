# Kyverno policy pack

These ClusterPolicies adapt checks from the [Kyverno policy library](https://github.com/kyverno/policies).
This pack targets **Kyverno v1.13.x**. The [engine defaults](../../defaults/versions.yaml#L64-L67)
pin the `kyverno` Helm chart to 3.3.0. [Chart 3.3.0](https://kyverno.github.io/kyverno/index.yaml)
ships Kyverno v1.13.0 and specifies `kubeVersion: >=1.25.0-0`.
The `kyverno` CLI for `kyverno apply` must match the admission controller's
minor version (v1.13.x).

## Policies

Select one Pod Security Standard. Both policies use the latest level
definition in Kyverno v1.13. Paths are relative to this directory.

- `pss-baseline.yaml` (`Enforce`) checks Pods against the Baseline standard.
- `pss-restricted.yaml` (`Enforce`) checks Pods against the Restricted standard.
- `best-practices/disallow-default-namespace.yaml` (`Enforce`) rejects workloads and Services in the `default` namespace.
- `best-practices/disallow-latest-tag.yaml` (`Enforce`) rejects images without a tag or digest and images tagged `latest`, even with a digest.
- `best-practices/require-probes.yaml` (`Enforce`) requires a readiness, liveness or startup probe for each application container.
- `best-practices/require-requests-limits.yaml` (`Enforce`) requires CPU and memory requests and a memory limit for each application container.
- `best-practices/require-ro-rootfs.yaml` (`Enforce`) requires read-only root filesystems for application, init and ephemeral containers.
- `admission/require-pod-disruption-budget.yaml` (`Enforce`) requires a matching PodDisruptionBudget for each Deployment and StatefulSet.
- `admission/add-networkpolicy.yaml` (`generate` with `synchronize: true`) creates a default-deny NetworkPolicy for ingress and egress in labeled namespaces.

## Scan a rendered chart

Set `PACK` to this directory and `CHART` to the chart directory. Run with Bash.

```bash
set -o pipefail
helm template sample "$CHART" --namespace sample |
  kyverno apply "$PACK/pss-baseline.yaml" "$PACK/best-practices" --resource -
```

For Restricted, replace `pss-baseline` with `pss-restricted`. If the rendered
object and request both omit the namespace, the namespace check assumes
`default`.

## Admission

The validation policies enforce cluster-wide. Use an isolated test cluster.
Set `PACK` to this directory and install Kyverno.

```bash
helm repo add kyverno https://kyverno.github.io/kyverno/
helm install kyverno kyverno/kyverno --namespace kyverno --create-namespace --version 3.3.0
```

Wait until the Kyverno controllers are ready. Apply one Pod Security Standard
and the five best-practice policies. For Restricted, replace
`pss-baseline.yaml` with `pss-restricted.yaml` before you run the commands.

```bash
kubectl apply -f "$PACK/pss-baseline.yaml"
kubectl apply -f "$PACK/best-practices/"
```

The two policies under `admission/` need extra context. Keep them out of the
scan above. Run only the commands for the policies you select.

- `require-pod-disruption-budget` counts budgets in the workload namespace.
  Create the budget before the Deployment or StatefulSet. Use a nonempty
  `matchLabels` selector that matches the Pod template. The check excludes
  selectors with `matchExpressions`. An offline test must supply the
  `matchingBudgets` context value for each workload.

  ```bash
  kubectl apply -f "$PACK/admission/require-pod-disruption-budget.yaml"
  ```

- `add-networkpolicy` generates and synchronizes a default-deny NetworkPolicy
  for ingress and egress. Only label a test Namespace with
  `helm-testgrid-matrix.io/add-networkpolicy=true` if you intend to isolate
  all its Pods. The Kyverno background controller needs permission to manage
  NetworkPolicies. A rendered chart cannot prove generation or enforcement.

  ```bash
  kubectl apply -f "$PACK/admission/add-networkpolicy.yaml"
  ```
