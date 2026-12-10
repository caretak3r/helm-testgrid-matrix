# grafana

Installs Grafana from the `grafana-community/grafana` chart with the dashboard
sidecar enabled. The helm-testgrid-matrix scenario made from this primer
verifies that the consumer chart can:

1. Ship a Grafana dashboard as a ConfigMap with the sidecar label
2. Have the Grafana sidecar load that dashboard with no manual import
3. Keep a fixed dashboard `uid`, so links and alerts that point at it stay valid

## What

The Grafana chart runs a `k8s-sidecar` container (`grafana-sc-dashboard`) next
to Grafana. The sidecar watches ConfigMaps (and Secrets) with a label
(`grafana_dashboard` by default) and writes each `*.json` key into the Grafana
provisioning directory. Grafana then serves the dashboard as a provisioned
dashboard (`meta.provisioned: true`).

Product charts use this contract with a values toggle such as
`grafana.dashboards.enabled`, plus keys for the label, label value, target
namespace and folder. The generated reference product is
`examples/sample-product-chart/integration-charts/grafana/`.

## When

Use this primer when the consumer chart:

- Renders a ConfigMap with the label `grafana_dashboard` (or a configurable
  label key)
- Has values like `dashboards.enabled`, `grafana.dashboards.*` or
  `metrics.grafanaDashboard.*`
- Uses the `grafana_folder` annotation to set the dashboard folder

Detection signals:

| Signal | Where |
|--------|-------|
| label key `grafana_dashboard` (or `grafana_alert`) | `templates/*.yaml`, `values.yaml` |
| annotation `grafana_folder` | `templates/*.yaml` |
| dashboard JSON under `dashboards/` read with `.Files.Get` | chart tree |
| `kind: GrafanaDashboard` (`grafana.integreatly.org`) | Grafana Operator. Not this primer; the operator path is a separate entry |

The scanner (`scripts/introspect-chart.sh`) does not emit a signal for a
label-only contract yet. See Known gotchas.

## How

1. Preinstall `grafana-community/grafana` with `sidecar.dashboards.enabled=true`,
   `searchNamespace: ALL` and `folderAnnotation: grafana_folder`.
2. Install the product with its dashboard toggle on.
3. The `smoke-script` probe reads the chart-generated admin Secret, opens a
   port-forward to the Grafana Service and queries the HTTP API.

## Cluster preinstall

Chart repo: `https://grafana-community.github.io/helm-charts` (OCI mirror
`ghcr.io/grafana-community/helm-charts/grafana`). Pinned version: **14.8.0**
(Grafana 13.4.0).

```yaml
- kind: helm
  chart: grafana-community/grafana
  version: 14.8.0
  release: grafana
  namespace: grafana
  repo:
    name: grafana-community
    url: "https://grafana-community.github.io/helm-charts"
  values: chart-test/fixtures/observability/grafana-sidecar-values.yaml
  wait: pods-ready
  wait_timeout: 10m
```

Values fixture (`chart-test/fixtures/observability/grafana-sidecar-values.yaml`):

```yaml
testFramework:
  enabled: false
persistence:
  enabled: false
sidecar:
  dashboards:
    enabled: true
    label: grafana_dashboard
    labelValue: "1"
    searchNamespace: ALL
    folderAnnotation: grafana_folder
    provider:
      foldersFromFilesStructure: true
```

Product values (scenario `product.set`):

```yaml
grafana.dashboards.enabled: true
```

## Variants

| Variant | Scenario file | What it verifies |
|---------|--------------|------------------|
| **dashboard-live** | `observability-grafana-dashboard-live.yaml` | Sidecar loads the product dashboard; the Grafana API returns the fixed uid, title and folder |

## Assertions

`chart-test/assertions/grafana-live.sh` (via `smoke-script`) proves, in order:

1. A Running Grafana pod has Ready `grafana` and `grafana-sc-dashboard`
   containers, and the sidecar env `LABEL` is `grafana_dashboard`.
2. The product namespace has exactly one ConfigMap for the release with
   `grafana_dashboard=1`, and its `*.json` keys hold exactly the expected uid.
3. Credentials come from Secret `grafana/grafana` (`admin-user`,
   `admin-password`). The probe keeps them in a 0600 curl config file in a
   private temp directory. It never prints them and never puts them on a
   command line.
4. An unauthenticated `GET /api/dashboards/uid/<uid>` returns 401, and
   `GET /api/user` with the credentials returns the admin login.
5. `GET /api/dashboards/uid/htm-sample-product-overview` returns 200 with
   `dashboard.uid`, `dashboard.title` = `Sample Product Overview`,
   `meta.folderTitle` = `Sample Product` and `meta.provisioned` = `true`.
   The probe polls for up to `GRAFANA_SYNC_TIMEOUT` seconds (default 180).
6. Negative control: an unknown uid returns 404.

Evidence goes to `$ARTIFACTS_DIR/grafana-proof/` (`dashboard.json`,
`product-configmap.json`, `health.json`, `summary.txt`). The probe creates no
cluster objects; it stops its port-forward and removes its temp directory on
exit.

Hermetic test: `engine/scripts/tests/grafana-probe.bats`.

## Known gotchas

- **Old repo is deprecated.** `grafana/grafana` in
  `https://grafana.github.io/helm-charts` stopped at 10.5.15 (2026-01-30). Use
  `grafana-community/grafana`. kube-prometheus-stack pulls the same chart.
- **The Grafana image is distroless.** `kubectl exec ... curl` does not work.
  Query the API from the host through `kubectl port-forward svc/grafana :80`.
- **Default `searchNamespace` is the Grafana namespace only.** Set
  `searchNamespace: ALL` (cluster RBAC, the chart default
  `rbac.namespaced: false`) or list the product namespace.
- **`labelValue` must match.** The chart default `labelValue: ""` matches any
  value. kube-prometheus-stack sets `"1"`. The product chart sets `"1"`.
- **Folder needs two settings.** `folderAnnotation: grafana_folder` makes the
  sidecar write into a subdirectory, and `provider.foldersFromFilesStructure:
  true` makes Grafana turn that subdirectory into a folder. With only one of
  them the dashboard lands in `General`.
- **The sidecar loads asynchronously.** The dashboard can appear seconds after
  the product install. Poll; do not check once.
- **Scanner gap.** `introspect-chart.sh` emits signals only from `kind:`
  values, so a label-only contract has no signal, and
  `engine/scripts/tests/chart-scan.bats` (primer/signal parity) needs a new
  `grafana-dashboard` signal in `references/signals.yaml`.
- **License.** Grafana is AGPL-3.0. That is acceptable for a CI fixture, but
  note it in a licensing review.

## References

- grafana-community chart values: https://github.com/grafana-community/helm-charts/blob/main/charts/grafana/values.yaml
- Chart move: https://github.com/grafana/helm-charts/issues/4087
- Artifact Hub: https://artifacthub.io/packages/helm/grafana-community/grafana
- Grafana dashboard HTTP API: https://grafana.com/docs/grafana/latest/developers/http_api/dashboard/
