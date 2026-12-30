# Vertical Pod Autoscaler — Update Modes and the HPA Guard

## What

The Vertical Pod Autoscaler (VPA) watches pod use and recommends CPU and
memory requests. The update mode decides what happens to pods:

| updateMode | Effect |
|---|---|
| `Off` | The VPA only writes `status.recommendation`. No pod changes. |
| `Initial` | The admission controller sets requests on new pods. Running pods stay. |
| `Recreate` | The updater evicts pods outside the recommended range. New pods get the requests. `Auto` is the deprecated name. |

## When

| Situation | Decision |
|---|---|
| Chart renders kind `VerticalPodAutoscaler` | Use this primer |
| Chart renders a `HorizontalPodAutoscaler` on cpu or memory and a VPA that acts on the same resource | The `hpa-vpa-conflict` assert must FAIL |
| Chart has only an HPA | Use `hpa-present`; this primer does not apply |

## Detection signals

The scanner emits the `autoscaling` signal for `VerticalPodAutoscaler`,
`HorizontalPodAutoscaler` and KEDA `ScaledObject` templates.

## How

Reference product chart: `examples/sample-product-chart/integration-charts/vpa/`.

Cluster preinstall (versions pinned in the scenarios):

- metrics-server 3.13.1 (chart) with `--kubelet-insecure-tls` on kind
- `fairwinds-stable/vpa` 5.2.3 (VPA 1.7.1) from `https://charts.fairwinds.com/stable`,
  with `recommender-interval` and `updater-interval` set to 15s

Scenarios:

- `autoscaling-vpa-update-modes`: probe `chart-test/assertions/vpa-update-modes-live.sh` (L3).
- `autoscaling-vpa-hpa-conflict-guard`: engine assert `hpa-vpa-conflict` (L1).

Not covered: `InPlaceOrRecreate` (needs a feature gate).
