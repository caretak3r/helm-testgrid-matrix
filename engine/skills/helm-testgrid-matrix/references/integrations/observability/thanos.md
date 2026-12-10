# thanos

Installs Prometheus with the Thanos sidecar (kube-prometheus-stack) and Thanos
Query (thanos-community chart). No object storage. The helm-testgrid-matrix
scenarios generated against this primer verify that the consumer chart can:

1. Expose Prometheus metrics on a named Service port
2. Ship a `ServiceMonitor` (`monitoring.coreos.com/v1`) that the
   kube-prometheus-stack Prometheus selects
3. Put its own labels on every scraped series (`targetLabels`)
4. Have those series reach Thanos Query through the sidecar StoreAPI, with
   the Prometheus external labels attached and replica labels deduplicated

## What

Thanos gives a global PromQL view over one or more Prometheus servers. The
Thanos sidecar runs in the Prometheus pod and serves the local TSDB over the
gRPC StoreAPI. Thanos Query fans out PromQL to each StoreAPI endpoint, merges
the results and removes replica labels (dedup).

The product does not talk to Thanos directly. Its contract is the
Prometheus Operator `ServiceMonitor` CRD plus the label set on its Service.
If the ServiceMonitor is not selected, or the labels are wrong, the product
series never reach Thanos Query.

## When

Use this primer when the consumer chart:

- Ships a `ServiceMonitor` (or `PodMonitor`) template
- Is deployed at customers that run Thanos (or another global query layer)
  on top of Prometheus
- Relies on its own labels (team, tier, tenant) to route alerts or
  dashboards

## Detection signals

The chart scanner and a human reader can find the integration through:

- `kind: ServiceMonitor` or `kind: PodMonitor` in `templates/`
- `apiVersion: monitoring.coreos.com/v1`
- Values keys like `metrics.serviceMonitor.enabled`,
  `serviceMonitor.labels`, `serviceMonitor.targetLabels`
- A Service port named `metrics` or `http-metrics`
- `.Capabilities.APIVersions.Has "monitoring.coreos.com/v1"` guards

## Pinned charts

| Chart | Repo | Version | App version |
|-------|------|---------|-------------|
| `prometheus-community/kube-prometheus-stack` | `https://prometheus-community.github.io/helm-charts` | `94.7.1` | operator v0.95.2 |
| `thanos-community/thanos` | `https://thanos-community.github.io/helm-charts` | `0.54.1` | Thanos v0.42.5 |

Do not use `bitnami/thanos`. The Bitnami chart is frozen and its images left
the public registry. The thanos-community chart is the maintained chart.

## Cluster preinstall

```yaml
# Step 1: Prometheus Operator + CRDs + Prometheus with the Thanos sidecar.
- kind: helm
  chart: prometheus-community/kube-prometheus-stack
  version: 94.7.1
  release: kps
  namespace: monitoring
  repo:
    name: prometheus-community
    url: "https://prometheus-community.github.io/helm-charts"
  values: chart-test/fixtures/observability/thanos-kps-values.yaml
  wait: pods-ready
  wait_timeout: 8m

# Step 2: Thanos Query only. The chart renders a PrometheusRule, so the
# kps CRDs must exist first.
- kind: helm
  chart: thanos-community/thanos
  version: 0.54.1
  release: thanos
  namespace: thanos
  repo:
    name: thanos-community
    url: "https://thanos-community.github.io/helm-charts"
  values: chart-test/fixtures/observability/thanos-query-values.yaml
  wait: pods-ready
  wait_timeout: 5m
```

Key kube-prometheus-stack values (`thanos-kps-values.yaml`):

```yaml
fullnameOverride: kps          # stable Service names: kps-thanos-discovery
prometheus:
  thanosService:
    enabled: true              # headless Service, port grpc 10901
  prometheusSpec:
    externalLabels:
      cluster: helm-testgrid-matrix
    thanos:
      image: quay.io/thanos/thanos:v0.42.5   # non-empty => sidecar rendered
```

Grafana, Alertmanager, node-exporter, kube-state-metrics, default rules,
operator admission webhooks and control-plane scrapes are off to fit one kind
node.

Key Thanos values (`thanos-query-values.yaml`):

```yaml
bucket: {enabled: false}
compactor: {enabled: false}
storegateway: {enabled: false}
receive: {enabled: false}
ruler: {enabled: false}
queryFrontend: {enabled: false}
query:
  enabled: true
  endpoints:
    autogen: {enabled: false}
    static:
      - dnssrv+_grpc._tcp.kps-thanos-discovery.monitoring.svc.cluster.local
```

## Standard values-override pattern

```yaml
metrics:
  serviceMonitor:
    enabled: true
    labels:
      release: kps   # matches the kps serviceMonitorSelector
```

The reference product chart is
`examples/sample-product-chart/integration-charts/thanos` (orders-api). Its
Service carries `product.example.com/tier=backend` and
`product.example.com/team=payments`. The ServiceMonitor copies both onto each
series through `targetLabels`.

## What the probe proves

Scenario: `observability-thanos-query-live` (tier `live`, depth L3).
Probe: `chart-test/assertions/thanos-live.sh`, run as a `smoke-script`
assert. All HTTP calls go through the API server service proxy
(`kubectl get --raw`), so the probe creates no cluster objects.

1. A ServiceMonitor for the product release exists and has
   `release=kps`.
2. Thanos Query `/api/v1/stores` lists one or more sidecar StoreAPI
   endpoints with no `lastError`.
3. Thanos Query `/api/v1/query?query=version{namespace="sample"}&dedup=true`
   returns one or more series with all of these labels:
   `namespace=sample`, `product_example_com_tier=backend`,
   `product_example_com_team=payments`, `cluster=helm-testgrid-matrix`.
   No series has `prometheus_replica` (dedup removed it).

The probe writes `servicemonitors.json`, `stores.json` and `query.json` to
`$ARTIFACTS_DIR/thanos/`. It polls steps 2 and 3 (default 60 x 5s) because
the operator creates the Prometheus pod after the kps Helm release is ready,
and the first scrape takes one scrape interval.

## Gotchas

- **Sidecar missing** → kps renders the sidecar only when
  `prometheus.prometheusSpec.thanos` is non-empty. Set `thanos.image`.
- **Discovery Service name** → without `fullnameOverride`, the Service is
  `<release>-kube-prometheus-stack-thanos-discovery` (or a truncated form).
  Pin `fullnameOverride: kps` so the Query endpoint is stable.
- **ServiceMonitor ignored** → kps selects monitors with
  `release: <kps release>` by default. A product ServiceMonitor without that
  label is silently skipped. Failure signal: probe step 3 times out with no
  series; Prometheus `/api/v1/targets` has no `serviceMonitor/sample/...` pool.
- **Label names change** → Prometheus sanitizes `targetLabels`:
  `product.example.com/tier` becomes `product_example_com_tier`. Assert on
  the sanitized name.
- **Install order** → the thanos-community chart renders a `PrometheusRule`.
  Install kube-prometheus-stack first, or the Thanos install fails with
  `no matches for kind "PrometheusRule"`.
- **Image architecture** → `quay.io/brancz/prometheus-example-app:v0.5.0`
  is amd64 only. Use `v0.6.0` on arm64 hosts.
- **Stores API shape** → `/api/v1/stores` groups endpoints by component type
  (`data.sidecar[]`). An unhealthy endpoint has a non-empty `lastError`.

## References

- [kube-prometheus-stack chart](https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack)
- [thanos-community Helm charts](https://github.com/thanos-community/helm-charts)
- [Thanos sidecar](https://thanos.io/tip/components/sidecar.md/)
- [Thanos Query](https://thanos.io/tip/components/query.md/)
- [Prometheus Operator ServiceMonitor](https://prometheus-operator.dev/docs/api-reference/api/#monitoring.coreos.com/v1.ServiceMonitor)
