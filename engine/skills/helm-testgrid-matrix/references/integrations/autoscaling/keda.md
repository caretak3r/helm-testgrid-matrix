# KEDA — ScaledObject Scale From Zero and To Zero

## What

KEDA scales a workload with a `ScaledObject`. With `minReplicaCount: 0` it
scales to zero when the trigger is inactive and back up when it is active.

## When

| Situation | Decision |
|---|---|
| Chart renders kind `ScaledObject` or `ScaledJob` | Use this primer |
| Chart gives the workload a fixed `spec.replicas` and a ScaledObject | A Helm upgrade resets the replicas; omit `spec.replicas` |
| `helm install --wait` fails with "Deployment generation is 2, but latest observed generation is 1" | KEDA scaled the new Deployment down while Helm waited (1 of 3 live runs). Set `spec.replicas: 0` when the trigger starts at zero, as the reference chart does |

## Detection signals

The scanner emits the `autoscaling` signal for a `ScaledObject` template.

## How

Reference product chart: `examples/sample-product-chart/integration-charts/keda/`.
The trigger is `metrics-api` against an in-cluster nginx that serves
`/metric.json`; it needs no external service. The probe changes the value
with `kubectl exec`.

Cluster preinstall: `kedacore/keda` 2.21.2 from `https://kedacore.github.io/charts`.

Scenario `autoscaling-keda-scale-zero` runs `chart-test/assertions/keda-scale-zero-live.sh` (L3).
