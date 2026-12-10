# Alertmanager — Product Alerts Routed Through AlertmanagerConfig

## What

Alertmanager receives alerts from Prometheus, groups them, and sends
notifications to receivers (webhook, Slack, PagerDuty, email). With the
Prometheus Operator, a product chart does not edit the global Alertmanager
configuration. It ships two custom resources in its own namespace:

- `PrometheusRule` (`monitoring.coreos.com/v1`) — the alert rules.
- `AlertmanagerConfig` (`monitoring.coreos.com/v1alpha1`) — a route and the
  receivers for the product alerts. `v1alpha1` is the only served version at
  operator v0.95.2.

The operator merges each selected `AlertmanagerConfig` into the Alertmanager
configuration as a child route. It renames each receiver to
`<namespace>/<AlertmanagerConfig name>/<receiver name>`.

The helm-testgrid-matrix scenario for this primer verifies that the product
chart can:

1. Render a `PrometheusRule` that the Prometheus `ruleSelector` selects.
2. Render an `AlertmanagerConfig` that the Alertmanager
   `alertmanagerConfigSelector` selects.
3. Give its alerts the labels that the operator route matchers need.
4. Get a firing alert delivered to the product webhook receiver.

## When

| Situation | Decision |
|---|---|
| The chart has a `PrometheusRule` or `AlertmanagerConfig` template | Run this primer |
| The chart only has `ServiceMonitor`/`PodMonitor` | Use the Prometheus (A1) primer; this primer is not necessary |
| The cluster uses a standalone Alertmanager without the operator | Not covered. The product cannot ship routes as CRs; it must document a global config snippet |
| The platform team sets label selectors on rules or configs | Set the product `ruleLabels`/`configLabels` to match (strict mode, the default here) |

## Detection signals

| Signal | Source | Meaning |
|---|---|---|
| `kind: PrometheusRule` in `templates/` | literal kind | The product defines alerts |
| `kind: AlertmanagerConfig` in `templates/` | literal kind | The product defines alert routing |
| Values keys such as `alerting.enabled`, `prometheusRule.enabled`, `ruleLabels`, `additionalLabels` | values.yaml | The integration is behind a toggle; the scenario must turn it on |

The scanner has no signal for these kinds today. The proposed signal is
`prometheus-operator` (kind is one of `ServiceMonitor`, `PodMonitor`,
`PrometheusRule`, `Probe`, `ScrapeConfig`, `AlertmanagerConfig`).

## How

### Product chart

The generated product chart is
`examples/sample-product-chart/integration-charts/alertmanager`
(chart name `incident-bridge`). It deploys a small webhook receiver
(Deployment + Service, port 8080). The receiver keeps the last 50 payloads
and returns them at `GET /received`. With `alerting.enabled: true` the chart
also renders:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: sample-incident-bridge
  labels:
    release: kps                 # from alerting.ruleLabels
spec:
  groups:
    - name: sample-incident-bridge.heartbeat
      rules:
        - alert: IncidentBridgeHeartbeat
          expr: vector(1)        # always fires
          labels:
            product: "incident-bridge"
            namespace: "sample"  # required by the OnNamespace matcher
---
apiVersion: monitoring.coreos.com/v1alpha1
kind: AlertmanagerConfig
metadata:
  name: sample-incident-bridge
  labels:
    release: kps                 # from alerting.configLabels
spec:
  route:
    receiver: incident-bridge
    groupWait: 5s
    matchers:
      - {name: product, value: "incident-bridge", matchType: "="}
  receivers:
    - name: incident-bridge
      webhookConfigs:
        - url: "http://sample-incident-bridge.sample.svc:8080/alerts"
```

### Values wiring

| Value | Scenario setting | Why |
|---|---|---|
| `alerting.enabled` | `true` | Renders both CRs |
| `alerting.ruleLabels` | `{release: kps}` | kps default `ruleSelectorNilUsesHelmValues: true` selects only rules with `release: <kps release>` |
| `alerting.configLabels` | `{release: kps}` | The fixture sets `alertmanagerConfigSelector.matchLabels.release: kps` |
| `alerting.productLabel` | `incident-bridge` | The route matcher and the probe use this label |

## Cluster preinstall

```yaml
- kind: helm
  chart: prometheus-community/kube-prometheus-stack
  version: 94.7.1               # operator v0.95.2
  release: kps
  namespace: monitoring
  repo:
    name: prometheus-community
    url: "https://prometheus-community.github.io/helm-charts"
  values: chart-test/fixtures/observability/alertmanager-kps-values.yaml
  wait: pods-ready
  wait_timeout: 8m
```

The values fixture sets `fullnameOverride: kps`, so the Services are
`monitoring/kps-prometheus:9090` and `monitoring/kps-alertmanager:9093`. It
turns off Grafana, kube-state-metrics, node-exporter, every control-plane
scrape target and `defaultRules`. The only alert in the cluster is the product
alert. The fixture keeps the strict rule selector and adds a label selector
for `AlertmanagerConfig`.

### Preinstall values rationale

| Setting | Why |
|---|---|
| `defaultRules.create: false` | No `Watchdog` or other default alert can satisfy or confuse the probe |
| `prometheus.prometheusSpec.evaluationInterval: 15s` | The heartbeat fires within one evaluation |
| `alertmanager.alertmanagerSpec.alertmanagerConfigSelector.matchLabels.release: kps` | Proves the product can satisfy a platform label selector |
| `alertmanagerConfigMatcherStrategy.type: OnNamespace` | Operator default, stated explicitly; routes only match alerts with `namespace=<config namespace>` |
| Small `resources.requests` | Fits a one-node kind cluster |

## What the probe proves

Scenario: `examples/sample-product-chart/chart-test/scenarios/observability/observability-alertmanager-live.yaml`.
Probe: `chart-test/assertions/alertmanager-live.sh` (`smoke-script`).
Hermetic test: `engine/scripts/tests/alertmanager-probe.bats`.

The probe reads only. It uses the API server Service proxy
(`kubectl get --raw /api/v1/namespaces/<ns>/services/http:<svc>:<port>/proxy/...`),
so it creates no port-forward, pod or other object. It writes all evidence to
`$ARTIFACTS_DIR/alertmanager-proof/`.

1. `PrometheusRule sample/sample-incident-bridge` defines exactly one
   `IncidentBridgeHeartbeat` with `product=incident-bridge` and
   `namespace=sample`.
2. `AlertmanagerConfig sample/sample-incident-bridge` routes
   `product=incident-bridge` to receiver `incident-bridge` with the exact
   webhook URL of the product Service.
3. Within 300 s, all of these are true at the same time:
   - Prometheus `GET /api/v1/rules?type=alert` shows the rule `firing` with a
     firing alert that has `product=incident-bridge`.
   - Alertmanager `GET /api/v2/alerts?active=true` shows the alert `active`
     with receiver `sample/sample-incident-bridge/incident-bridge`.
   - The product receiver `GET /received` has a `firing` payload from that
     receiver with an alert where `alertname=IncidentBridgeHeartbeat` and
     `product=incident-bridge`.

The probe fails on a missing object, a wrong label, a wrong receiver, a
`null`-only route, a suppressed alert, a resolved-only delivery, or a timeout.
It never reports SKIP.

## Known gotchas

- **`vector(1)` has no labels.** With the `OnNamespace` matcher strategy the
  operator adds `namespace="<config namespace>"` to every
  `AlertmanagerConfig` route. An alert without a `namespace` label never
  matches, and Alertmanager sends it to the global default receiver
  (`null` in kps). Real product alerts from scraped series usually have the
  label; synthetic or `absent()` alerts do not. Set it in the rule labels.
- **Strict selectors are the kps default.** `ruleSelectorNilUsesHelmValues:
  true` means Prometheus ignores a `PrometheusRule` without
  `release: <kps release>`. Nothing reports an error. The product chart must
  expose a way to add labels to the rule and the config.
- **An empty `alertmanagerConfigSelector` selects all configs.** kps renders
  `alertmanagerConfigSelector: {}` when the value is empty. Many platforms
  set a label selector, so the fixture sets one to prove the product can
  satisfy it.
- **Receiver names change.** Alertmanager shows
  `<namespace>/<config name>/<receiver name>`, not the receiver name from the
  CR. Match on the full name.
- **`v1alpha1` only.** Operator v0.95.2 serves `AlertmanagerConfig` only as
  `monitoring.coreos.com/v1alpha1`. A chart that renders `v1beta1` fails to
  install.
- **CRDs before the product.** The product install fails with
  `no matches for kind "PrometheusRule"` if kps (or the CRD chart) is not
  installed first.
- **Operator pods have their own instance label.** The Prometheus and
  Alertmanager pods carry `app.kubernetes.io/instance=kps-prometheus` and
  `kps-alertmanager`, not `kps`. A `pods-ready` assert on the `monitoring`
  namespace needs an explicit selector. Without it the assert uses the
  product release name and finds no pods. `run-scenario.sh` rejects `(` and
  `)` in assert fields, so a set-based `in (...)` selector is not possible.
  Use one `pods-ready` assert per instance: `kps`, `kps-prometheus` and
  `kps-alertmanager`.
- **Delivery takes time.** Rule evaluation (15 s), the route `groupWait` (5 s)
  and the operator config reload add up to about 30-90 s on kind. The probe
  polls for up to 300 s.

## References

- [kube-prometheus-stack chart](https://artifacthub.io/packages/helm/prometheus-community/kube-prometheus-stack)
- [AlertmanagerConfig API](https://prometheus-operator.dev/docs/api-reference/api/#monitoring.coreos.com/v1alpha1.AlertmanagerConfig)
- [Alertmanager webhook payload](https://prometheus.io/docs/alerting/latest/configuration/#webhook_config)
- [Alertmanager API v2](https://github.com/prometheus/alertmanager/blob/main/api/v2/openapi.yaml)

