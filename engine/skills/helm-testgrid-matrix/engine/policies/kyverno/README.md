# Kyverno policy pack

These ClusterPolicies adapt checks from the [Kyverno policy library](https://github.com/kyverno/policies).
Select one Pod Security Standard. Both use the latest level definition in the
installed Kyverno version. Use the same version for scanning and admission.

## Scan a rendered chart

Set `PACK` to this directory and `CHART` to the chart directory. Run with Bash.

```bash
set -o pipefail
helm template sample "$CHART" --namespace sample |
  kyverno apply "$PACK/pss-baseline.yaml" "$PACK/best-practices" --resource -
```

For Restricted, replace `pss-baseline` with `pss-restricted`. The five additional
checks cover read-only root filesystems, image tags, probes, resource requests
and limits, and namespace selection. If the rendered object and request both
omit the namespace, the namespace check assumes `default`.

## Admission

The validation policies enforce cluster-wide. Select policies individually on
an isolated test cluster. The two policies under `admission` need extra context.
Keep them out of the scan above.

- `require-pod-disruption-budget` counts budgets in the workload namespace.
  Create the budget before the Deployment or StatefulSet. Use a nonempty
  `matchLabels` selector that matches the Pod template. The check excludes
  selectors with `matchExpressions`. An offline test must supply the
  `matchingBudgets` context value for each workload.
- `add-networkpolicy` generates and synchronizes a default-deny NetworkPolicy
  for ingress and egress. Only label a test Namespace with
  `helm-testgrid-matrix.io/add-networkpolicy=true` if you intend to isolate
  all its Pods. The Kyverno background controller needs permission to manage
  NetworkPolicies. A rendered chart cannot prove generation or enforcement.
