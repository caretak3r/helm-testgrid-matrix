# Authoring scenarios

A **scenario** is one YAML file describing a customer-shaped cluster, the
product chart deployed into it, and the assertions that define "this
worked." Scenarios live in your chart repo under
`chart-test/scenarios/` and are versioned with the chart.

## Anatomy

```yaml
id: customer-a-istio                          # stable lowercase identifier
name: "Customer A — Istio mesh + cert-manager"
description: "Customer A's profile: istio sidecar injection, …"
labels: { customer: A, mesh: istio }

cluster:
  provider: kind                              # local providers: kind | k3d | minikube
  k8s_version: v1.30.0
  config: chart-test/fixtures/kind-istio.yaml # optional --config for the provider
  preinstall:                                 # ordered list, applied before product chart
    - chart:     jetstack/cert-manager
      version:   v1.14.0
      release:   cert-manager
      namespace: cert-manager
      repo: { name: jetstack, url: "https://charts.jetstack.io" }
      values:    { installCRDs: true }
      wait:      pods-ready                   # none | helm-deployed | pods-ready
    - chart:     istio/base
      version:   1.21.0
      release:   istio-base
      namespace: istio-system
      repo: { name: istio, url: "https://blob.istio.io/istio-release/charts" }
      wait:      helm-deployed

product:
  chart:     ./chart                          # path (project-relative) or oci://… ref
  release:   my-product
  namespace: my-product
  values:    chart-test/fixtures/customer-A-values.yaml
  set:                                        # --set-json overrides on top of values
    image.tag: "v1.2.3"
  subcharts:                                  # informational; surfaces in dashboard rollup
    postgres: internal

asserts:                                      # at least one required
  - { type: helm-status-deployed, release: my-product, namespace: my-product }
  - { type: pods-ready,           namespace: my-product, timeout: 5m }
  - { type: service-reachable,    service: my-product-api.my-product, port: 8080, path: /healthz }
  - { type: smoke-script,         path: chart-test/assertions/upgrade-survives.sh }

tags: [nightly, customer-replica]             # which suites this scenario joins
mechanisms:                                   # rollup labels for the dashboard
  - addon:istio
  - addon:cert-manager
  - customer:A
```

A scenario that cannot run in a shared profile namespace sets the label
`unsupported_under_profile` to the reason, for example a fixed certificate that
names the original namespace, or a helm preinstall for a release that no profile addon
installs (the profile run fails with "Profile requires a deployed release"). `dispatch-swarm.sh --profile` then records the
scenario as SKIP with that reason and does not run it. Without `--profile` the
label has no effect.

A value in `product.set` keeps its YAML type. The engine passes it to Helm
with `--set-json`. Write `true`, not `"true"`, for a boolean, and `3`, not
`"3"`, for a number. Quote a value only when the chart needs a string, for
example an annotation, a label, or a version tag such as `"1.20"`.

## Product values validation

If the local chart directory contains `values.schema.json`, the scenario
runner checks the values with `helm template` before it accesses the cluster.
Helm applies chart defaults, then `product.values` files in order, then
resolved `product.intents`, then `product.set`. The install uses the same
values arguments. Charts without a local schema skip this check.

If Helm rejects the values, the runner stops with `status: FAIL` and
`fail_stage: schema-mismatch`. Read `artifacts/logs/schema-mismatch.log`
in the scenario report for the field and constraint. If Helm cannot check
the values, for example because a values file contains invalid YAML, the
stage is `values-preflight`. A template that needs a live cluster for
`lookup` can still run at install time after the schema check passes.

## Product lifecycle

Use this optional section to test a release across revisions. Omit it to
keep the normal install and one set of assertions.

```yaml
lifecycle:
  upgrade_from: {chart: oci://registry.example.com/app, version: "1.2.0"}
  idempotency: true
  rollback: true
```

1. For `upgrade_from`, supply both a chart and a version string. Use a
   fresh release name in the product namespace. Helm installs the old
   chart with its defaults as revision 1. It then upgrades the same
   release to `product.chart` with the scenario values. The runner uses
   `helm template --is-upgrade` for the target preflight and checks the
   upgraded release. For a local source, use a project path such as
   `./previous` or `./app-1.2.0.tgz`. Its chart version must match.
2. With `idempotency: true`, the runner upgrades the product again with
   the same values. It compares the output of `helm get manifest` before
   and after this step. A change, an empty response or a read failure
   fails the scenario. The comparison keeps manifest data in memory.
   If the manifests match, the runner repeats the assertions. You can
   enable this step without `upgrade_from`.
3. With `rollback: true`, the runner restores revision 1 and repeats the
   assertions. This step requires `upgrade_from`. Use checks that apply
   to both versions. If you also enable idempotency, the rollback still
   targets the original chart. Use live checks to verify the restored
   resources. Checks that render `product.chart` still use the target chart.

A failed step or assertion stops later steps. The runner appends each
set of checks to `result.yaml`. The repeated checks have `[idempotency]`
or `[rollback]` in their notes and separate logs in `artifacts/logs/`.
Helm failures use `fail_stage` values of `upgrade-from`, `upgrade`,
`idempotency` or `rollback`. The standalone replay command
[`apply-scenario.sh`](../engine/scripts/apply-scenario.sh) installs the
target and can check idempotency. Use
[`run-scenario.sh`](../engine/scripts/run-scenario.sh) for assertions
and rollback.

## Render drift

The runner saves the output of `helm template` in memory before installation.
It reuses the schema check's render when the chart has a schema. After
the product install or upgrade succeeds and before assertions run, it
reads the resources named in the render and writes
`artifacts/render-drift.yaml` in the scenario report.

- `match` means the compared fields agree.
- `drift` lists missing objects and field changes from the render to the live
  object. Each change gives an operation and a JSON Pointer path. For example,
  `replace` at `/spec/replicas` means the replica count changed.
- `unavailable` gives the reason the runner could not compare the resources.

The report omits field values. The comparison excludes Helm hooks, Secret
payloads, status and generated metadata such as resource versions and Helm
ownership labels. A null, empty or absent label or annotation map counts as
the same.

Expect drift on a real install. The report lists Kubernetes defaults and
admission changes. It also lists fields that the server sets, so a real
install of a small chart can show dozens of added paths. A render that was made
without a cluster can differ from the live objects when the chart uses `lookup`
or `.Capabilities`. The runner always writes the report. The report never
changes the scenario verdict. The whole live read stops after 120 seconds.
Set `CTS_RENDER_DRIFT_TIMEOUT` to a whole number from 1 to 999999 to change
this limit. Any other value gives 120. This includes zero, negative numbers,
decimals, numbers with a leading zero, and text. When the limit ends the
read, the report shows `unavailable` with the reason `live-read-timeout`. Each
request also stops after 10 seconds.

## CNI pre-manifests

`cluster.cni.pre_manifests` is a list of `https://` URLs. The engine applies each
one with `kubectl apply --server-side` after the cluster exists and before the
CNI install. Use it for CRDs that the CNI reads when it starts, for example the
Gateway API CRDs for Cilium Gateway API. `cluster.preinstall` runs after the CNI
and is too late for these. Other URL schemes fail validation.

## Path resolution

Every path field — `cluster.config`, `cluster.preinstall[].values` (if a
string), `product.chart`, `product.values` (string or list of strings), `asserts[].path` — is
resolved relative to the **project root** (the directory containing
`helm-testgrid-matrix.yaml`). The engine walks up from the scenario file
to find it.

## Built-in assertion types

These examples cover the checks in the sample above. See the
[registry](../engine/asserts/registry.yaml) for the full list, the
[schema](../engine/templates/scenario.schema.json) for each type's fields
and the [depth ladder](spec.md#assertion-depth-ladder) for what each level proves.

| Type | Fields | Passes when |
|------|--------|-------------|
| `pods-ready` | `namespace`, `selector?`, `timeout?`, `retries?` | At least one pod matches and all matching pods are Ready |
| `service-reachable` | `service` (`name.ns`), `port`, `path`, `expect`, `timeout` | HTTP GET from an ephemeral curl pod returns expected status |
| `helm-status-deployed` | `release`, `namespace` | `helm status -o json` reports `info.status = deployed` |
| `smoke-script` | `path` | The probe reports `ASSERTION_RESULT: PASS` or exits 0 without a valid result line. |

For a custom check, use a `smoke-script` probe or
[register a consumer assertion](../README.md#consumer-pluggability).

## Mechanism vocabulary

Free-form tags grouped by category prefix. The dashboard rolls up by
category. Use these conventions:

| Category | Examples | Meaning |
|----------|----------|---------|
| `addon:`     | `addon:istio`, `addon:cert-manager`, `addon:gatekeeper` | Preinstalled cluster addon present |
| `subchart:`  | `subchart:postgres-internal`, `subchart:redis-external` | Which subchart variant is exercised |
| `mesh:`      | `mesh:istio`, `mesh:linkerd`, `mesh:none` | Service mesh in play |
| `ingress:`   | `ingress:nginx`, `ingress:istio-gw`, `ingress:traefik` | Ingress controller in play |
| `customer:`  | `customer:A`, `customer:B` | Replicates a specific customer's setup |
| `cloud:`     | `cloud:eks`, `cloud:gke` | Authored cloud scenario |
| `version:`   | `version:1.29`, `version:1.30` | K8s version under test |

A scenario can declare any combination. Anything that doesn't match a
known prefix falls under `other:` in the dashboard.

## Tags vs mechanisms

- **Tags** decide *which suite* a scenario joins (`pr-subset`,
  `nightly`, `customer-replica`).
- **Mechanisms** decide *how it's grouped* in the dashboard's coverage
  rollup ("is `addon:istio` PASSING anywhere?").

Most scenarios will have several of each.

## Adding a customer-reported scenario

1. Customer files an issue with cluster details (addons, versions, configs).
2. Reproduce locally: copy `engine/templates/_scenario-template.yaml` from
   your engine checkout to `chart-test/scenarios/`. Fill in the customer's
   preinstalled addons.
3. Add both `customer-replica` and `nightly` to match the default filters
   for those two suites. Once the fix lands and
   the scenario flips green, optionally promote to `pr-subset` so future
   PRs can't regress it.
4. The YAML file is the test case — versioned with the chart, owned by
   the team.

See [customer-scenario-playbook.md](customer-scenario-playbook.md) for
the full intake → codification flow.

## Troubleshooting

### `pods-ready` fails with `0 release pods exist`

The assert checks for pods with `app.kubernetes.io/instance=<release>`.
The release comes from `product.release` or the `RELEASE` environment variable.
If no pods match, the assert checks workload labels in the release
manifest and verifies pod ownership.

For a preinstalled component, set `selector` to its pod labels. An explicit
selector overrides release discovery. This example selects Prometheus and
Alertmanager pods that do not have a `paused` label.

```yaml
asserts:
  - type: pods-ready
    namespace: monitoring
    selector: "app.kubernetes.io/name in (prometheus, alertmanager),!paused"
    timeout: 5m
```

Only `selector` permits parentheses, commas, exclamation marks and spaces
among the fields that the scenario loader checks. The loader still rejects
`"`, `'`, `` ` ``, `$`, `;`, `&`, `|`, `<`, `>`, tabs, line breaks and `..`.

Pod discovery and readiness share one timeout (default `5m`). If you omit
`retries`, the assert retries until the timeout. The delay starts at one
second and doubles up to 30 seconds. Set `retries: 0` for one attempt or
set a positive value to limit the number of additional attempts.

To find the real labels, run `kubectl get pods -n <namespace> --show-labels`.
