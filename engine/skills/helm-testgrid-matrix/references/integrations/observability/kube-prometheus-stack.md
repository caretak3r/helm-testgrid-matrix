# kube-prometheus-stack — Prometheus Operator Scraping and Rules

kube-prometheus-stack (kps) installs the Prometheus Operator, a Prometheus
instance and optional Alertmanager and Grafana. The helm-testgrid-matrix
scenario for kps verifies that the consumer chart can:

1. Render a `ServiceMonitor`, a `PodMonitor` and a `PrometheusRule`
   (`monitoring.coreos.com/v1`) behind a values toggle.
2. Set the label that the kps default selectors require (`release: <kps release>`).
3. Get every product pod scraped with target health `up`.
4. Get its rule group loaded and evaluated with rule health `ok`.

## What

The Prometheus Operator does not scrape Pods or Services directly. It watches
`ServiceMonitor`, `PodMonitor` and `PrometheusRule` objects, selects some of
them with label selectors on the `Prometheus` custom resource, and writes the
selected objects into the Prometheus configuration and rule files.

A product chart integrates with kps through these objects only. The contract is:

- the CRDs (`servicemonitors`, `podmonitors`, `prometheusrules` in group
  `monitoring.coreos.com`);
- a named metrics port on the Service (for a ServiceMonitor) or on the Pod
  container (for a PodMonitor);
- the labels on the objects, which must match the `Prometheus` selectors.

## Detection signals

A chart needs this primer when one of these is true:

| Signal | Where |
|---|---|
| `kind: ServiceMonitor`, `kind: PodMonitor`, `kind: PrometheusRule`, `kind: Probe`, `kind: ScrapeConfig` | `templates/` |
| `apiVersion: monitoring.coreos.com/v1` or `v1alpha1` | `templates/` |
| `.Capabilities.APIVersions.Has "monitoring.coreos.com/v1"` | `templates/` |
| Values keys such as `metrics.serviceMonitor.enabled`, `serviceMonitor.labels`, `serviceMonitor.additionalLabels`, `prometheusRule.enabled`, `monitoring.enabled` | `values.yaml` |
| A container port named `metrics` or `http-metrics` | `templates/` |

`prometheus.io/scrape` annotations are a different integration (annotation
scraping by the plain `prometheus` chart). kps ignores them by default.

## When

| Situation | Decision |
|---|---|
| The chart renders ServiceMonitor / PodMonitor / PrometheusRule | Use this primer and the live scenario |
| The chart has only `prometheus.io/scrape` annotations | Not this primer. kps does not read the annotations |
| The chart cannot set labels on its monitoring objects | Expect a FAIL with the kps defaults. Fix the chart (add a `labels` value) |
| The customer runs kps with `*SelectorNilUsesHelmValues: false` | Permissive mode. Labels are not required. Run the permissive variant (see Variants). The strict scenario still proves the chart supports the label |
| The customer runs kps with the defaults, or you do not know | Strict mode. Run the strict variant. Run the strict-unlabelled variant to prove what a missing label costs |

## How

### The release-label selector trap

kps sets these values to `true` by default:

```yaml
prometheus:
  prometheusSpec:
    serviceMonitorSelectorNilUsesHelmValues: true
    podMonitorSelectorNilUsesHelmValues: true
    ruleSelectorNilUsesHelmValues: true
```

When a value is `true` and the matching selector is empty, the chart renders
the selector as `matchLabels: {release: <kps release name>}`. Prometheus then
ignores every ServiceMonitor, PodMonitor and PrometheusRule that does not have
that label. The object is valid, `kubectl apply` succeeds, and the operator
logs nothing at the default level. Prometheus simply has no target.

This is the most common real failure. Do not change the kps selectors to make
the product pass. Keep the defaults and label the product objects:

```yaml
monitoring:
  enabled: true
  labels:
    release: kps   # must equal the kps Helm release name
```

The label value is the kps **release name**, not the namespace and not the
chart name. If the customer installs kps as `monitoring`, the label is
`release: monitoring`.

To see the selector on a live cluster:

```bash
kubectl -n monitoring get prometheus kps \
  -o jsonpath='{.spec.serviceMonitorSelector}{"\n"}{.spec.podMonitorSelector}{"\n"}{.spec.ruleSelector}{"\n"}'
```

### Product chart wiring

The reference product is
`examples/sample-product-chart/integration-charts/kube-prometheus-stack`
(chart name `storefront`). It has:

- a `web` Deployment with a Service. Its `nginx-prometheus-exporter` sidecar
  serves `/metrics` on the Service port `metrics`. The `ServiceMonitor`
  `<fullname>-web` scrapes it.
- a `worker` Deployment with no Service. Only the `PodMonitor`
  `<fullname>-worker` can scrape it (container port `metrics`).
- a `PrometheusRule` `<fullname>` with group `<fullname>.rules`: recording rule
  `storefront:nginx_connections_active:sum` and alert `StorefrontNginxDown`.

All three objects are behind `monitoring.enabled` (default `false`, because
the CRDs must exist first). `monitoring.labels` is merged onto all three.

## Cluster preinstall

```yaml
- kind: helm
  chart: prometheus-community/kube-prometheus-stack
  version: 94.6.0
  release: kps
  namespace: monitoring
  repo:
    name: prometheus-community
    url: "https://prometheus-community.github.io/helm-charts"
  values: chart-test/fixtures/observability/kube-prometheus-stack-values.yaml
  wait: pods-ready
  wait_timeout: 10m
```

Chart 94.6.0 ships Prometheus Operator v0.95.2. The values fixture is:

```yaml
fullnameOverride: kps
cleanPrometheusOperatorObjectNames: true
kubeEtcd: {enabled: false}
kubeControllerManager: {enabled: false}
kubeScheduler: {enabled: false}
kubeProxy: {enabled: false}
nodeExporter: {enabled: false}
defaultRules: {create: false}
grafana: {enabled: false}
alertmanager: {enabled: false}
prometheus:
  prometheusSpec:
    scrapeInterval: 15s
    evaluationInterval: 15s
    retention: 1h
```

### Preinstall values rationale

| Setting | Why |
|---|---|
| `fullnameOverride: kps` | Fixed names: Service `kps-prometheus` (port `http-web`), `Prometheus` CR `kps` |
| `*SelectorNilUsesHelmValues` not set | Keeps the default `release: kps` selectors, so the scenario tests the selector trap |
| control-plane monitors off | On kind, etcd, controller-manager, scheduler and kube-proxy do not expose metrics on reachable addresses. Their targets are always `down` |
| `nodeExporter`, `grafana`, `alertmanager` off | Less memory on one kind node. They are not part of this contract |
| `defaultRules.create: false` | Fewer rule groups. The probe filters on the product group |
| 15s intervals | The product targets and rules become visible in about 30 seconds |

## Variants

| Variant | Scenario file | kps selectors | Product label | Probe mode | What it verifies |
|---|---|---|---|---|---|
| Live strict | `observability-kube-prometheus-stack-live.yaml` | defaults (`release: kps`) | `release: kps` | `strict` | ServiceMonitor and PodMonitor targets `up` for every product pod, `nginx_up=1`, rule group loaded with health `ok`, recording rule returns a series |
| Live permissive | `observability-kube-prometheus-stack-permissive-live.yaml` | `*SelectorNilUsesHelmValues: false`, empty selectors | none | `permissive` | Same evidence as strict, for objects that carry no label |
| Live strict, unlabelled | `observability-kube-prometheus-stack-strict-unlabelled-live.yaml` | defaults (`release: kps`) | none | `strict-unlabelled` | Negative control: Prometheus is healthy, and no product target, no `nginx_up` series and no rule group appears |

Pick the variant by how the customer runs kps:

| Customer kps | Run | Do not expect |
|---|---|---|
| Defaults (most installs) | strict, and strict-unlabelled to show the cost of a missing label | Unlabelled objects to be scraped |
| `*SelectorNilUsesHelmValues: false` | permissive | The label to matter. The strict variant still proves the chart can set it |
| Unknown | strict and permissive. The chart passes both when it ships a `labels` value | A pass in one mode to imply the other |

The permissive and strict-unlabelled scenarios use the same product values and
differ only in the kps values, so the scrape difference comes from the
selectors alone. Both are tagged `nightly`. They are not in the `curated-live`
suite, which stays at 25 members.

The scenarios live under
`examples/sample-product-chart/chart-test/scenarios/observability/`. The strict
product values are
`chart-test/fixtures/observability/kube-prometheus-stack-product-values.yaml`.
The unlabelled product values are
`chart-test/fixtures/observability/kube-prometheus-stack-unlabelled-product-values.yaml`.
The kps values are `kube-prometheus-stack-values.yaml` (strict) and
`kube-prometheus-stack-permissive-values.yaml`. The permissive file sets
`serviceMonitorSelectorNilUsesHelmValues`, `podMonitorSelectorNilUsesHelmValues`,
`ruleSelectorNilUsesHelmValues` and `probeSelectorNilUsesHelmValues` to `false`
under `prometheus.prometheusSpec`. Each flag exists in chart 94.6.0.

## Assertions

The scenario runs `helm-status-deployed` for `kps` and `sample`, `pods-ready`
for `sample`, and the `smoke-script`
`chart-test/assertions/kube-prometheus-stack-live.sh`. The probe reads the
Prometheus HTTP API through the API-server service proxy:

```bash
kubectl get --raw \
  "/api/v1/namespaces/monitoring/services/kps-prometheus:http-web/proxy/api/v1/targets?state=active"
```

It needs no port-forward process and no curl. The probe:

1. Requires exactly one product ServiceMonitor, PodMonitor and PrometheusRule
   in the product namespace, each with `release=kps`. A missing label fails
   with the message `selector trap`.
2. Polls `/api/v1/targets` until scrape pool
   `serviceMonitor/<ns>/<sm>/0` is `up` for every Running web pod and
   `podMonitor/<ns>/<pm>/0` is `up` for every Running worker pod. The pod
   sets must be equal, not only overlap.
3. Queries `nginx_up{namespace="<ns>"}` and requires value `1` for every
   product pod.
4. Polls `/api/v1/rules` until exactly one group has the product group name
   and a rule file that contains `<ns>-<prometheusrule>-`, with every rule
   health `ok`.
5. Queries the recording rule for the product namespace and requires one or
   more series.

All checks filter on the product namespace, so kps self-monitoring targets
cannot change the result. Evidence goes to
`$ARTIFACTS_DIR/kube-prometheus-stack/`: `product-pods.txt`,
`targets-<ns>.json`, `query-nginx_up.json`, `rules-<group>.json`,
`query-recording-rule.json`. The probe creates no cluster objects. Tuning:
`KPS_PROBE_ATTEMPTS` (default 60) and `KPS_PROBE_INTERVAL` (default 5 seconds).

### Selector modes

All three scenarios run `kube-prometheus-stack-live.sh`. The permissive and
strict-unlabelled scenarios start it through a two-line wrapper that sets
`KPS_SELECTOR_MODE` (`kube-prometheus-stack-permissive-live.sh` and
`kube-prometheus-stack-strict-unlabelled-live.sh`), because `smoke-script`
takes no environment. The default mode is `strict`, with the checks above.

- `permissive`: the product objects must carry no `release` label, and the
  `serviceMonitorSelector`, `podMonitorSelector` and `ruleSelector` of the
  `Prometheus` custom resource must equal `{}`. A selector that is absent
  selects nothing, so it fails. Checks 2 to 5 then run unchanged.
- `strict-unlabelled`: the product objects must carry no `release` label and
  the three selectors must match `release: kps`. The probe first waits for
  Prometheus to show one `up` target (the positive control: an empty result
  from a dead API proves nothing). Then it polls `/api/v1/targets` for
  `KPS_ABSENCE_POLLS` (default 12) times and fails when any target of the
  product namespace appears. At the end it requires no `nginx_up` series and
  no rule file `<ns>-<prometheusrule>-` for the product.

Every mode prints `ASSERTION_RESULT: PASS|FAIL`. A passing run prints
`ASSERTION_DEPTH: L3`.

The hermetic test is `engine/scripts/tests/kube-prometheus-stack-probe.bats`.
It stubs `kubectl` and proves that the probe fails for each missing or wrong
piece of evidence in each mode.

## Engine asserts for scraping

Scenario `observability-servicemonitor-scrape-live` runs the same install with two
generic L3 asserts instead of a consumer script. Use them for any product that
exposes `/metrics` through a Service and ships a ServiceMonitor.

- `metrics-scrapeable` scrapes the product Service through the API-server
  proxy, as Prometheus does. It needs HTTP 200, a `text/plain` or
  `application/openmetrics-text` Content-Type, only comment or valid sample
  lines, and every name in `metrics` as a sample name. A name must match
  exactly: `nginx_up_total` does not satisfy `nginx_up`.
- `servicemonitor-scraped` reads the ServiceMonitor and proves its selector
  (`matchLabels` and `matchExpressions`, in the `namespaceSelector` namespaces)
  matches a Service, and that each endpoint `port` name exists on that Service.
  It then waits until Prometheus has loaded a config after the last change of
  the ServiceMonitor spec (`/api/v1/status/runtimeinfo`, `lastConfigTime`), and
  that the running config (`/api/v1/status/config`) holds the scrape jobs of
  the operator Secret `prometheus-<name>` (written after that change), then
  polls `/api/v1/targets` until every target in scrape pool
  `serviceMonitor/<ns>/<name>/` matches the current spec and is `up`. An edit
  that changes no generated config never causes a reload, so it fails after
  the timeout; so does edit-then-restore within about 40 s. The Secret check
  sees changed and added fields, not a removed optional field (`params`,
  `honorLabels`): an unrelated reload before the operator rewrites the Secret
  can let such a removal pass. It fails with a different message for
  a selector that matches nothing, a wrong port name, and a ServiceMonitor that
  Prometheus does not select (no target in the pool).

The sample chart exposes no metrics, so the scenario uses the storefront
integration chart (nginx and nginx-prometheus-exporter).

## Known gotchas

- **Release-label selector trap** — See above. A product object without
  `release: <kps release>` is ignored with no error. The probe checks the
  label before it reads Prometheus, so the failure message names the cause.
  The strict-unlabelled variant proves the trap on purpose.

- **Permissive needs `*SelectorNilUsesHelmValues: false`** — Setting only the
  selector to `{}` is not enough. While the flag is `true`, the chart replaces
  an empty selector with `release: <kps release>`.

- **CRDs before the product** — `monitoring.enabled=true` renders
  `monitoring.coreos.com` objects. Without the CRDs, the product install fails
  with `no matches for kind "ServiceMonitor"`. Install kps first, or keep
  `monitoring.enabled=false` in the default values.

- **Scrape pool names** — The operator names scrape pools
  `serviceMonitor/<ns>/<name>/<endpoint-index>` and
  `podMonitor/<ns>/<name>/<endpoint-index>`. Use these names. The `job` label
  is different: for a ServiceMonitor it is the Service name by default.

- **Rule group names are not unique** — Prometheus keeps the group name from
  the PrometheusRule, so two namespaces can load groups with the same name.
  The operator writes each object to a file named
  `<ns>-<prometheusrule-name>-<uid>.yaml`. Match the file as well as the name.

- **The Prometheus pod starts after `helm --wait`** — The operator creates
  StatefulSet `prometheus-kps` after the chart install returns. The
  `pods-ready` wait can finish before `prometheus-kps-0` exists. Poll the API;
  do not read it once.

- **Webhook certgen jobs** — kps 94.x runs `kube-webhook-certgen` hook jobs.
  Their hook-delete policy is `hook-succeeded`, so the completed pods do not
  block `pods-ready`.

- **The worker needs a PodMonitor** — A pod with no Service cannot be scraped
  by a ServiceMonitor. Products that run workers or jobs without Services
  must ship a PodMonitor for them.

- **Exporter image** — `nginx-prometheus-exporter` is not on
  `public.ecr.aws`. The product uses `ghcr.io/nginx/nginx-prometheus-exporter:1.5.1`.

## References

- [kube-prometheus-stack on Artifact Hub](https://artifacthub.io/packages/helm/prometheus-community/kube-prometheus-stack)
- [kube-prometheus-stack values.yaml](https://github.com/prometheus-community/helm-charts/blob/main/charts/kube-prometheus-stack/values.yaml)
- [Prometheus Operator API reference](https://prometheus-operator.dev/docs/api-reference/api/)
- [Prometheus HTTP API](https://prometheus.io/docs/prometheus/latest/querying/api/)
