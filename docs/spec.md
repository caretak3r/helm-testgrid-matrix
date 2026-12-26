# Helm Testgrid Matrix specification

**Current behavior · 2026-12-19.** Use this specification for the engine
and its bundled copy. The [delivery status](#delivery-status) tracks the
earlier proposals.

A chart maintainer needs to know which customer configurations work and
what failed in the others. A **scenario** installs one chart with specific
values and prerequisites, then checks the result. A **suite** selects
scenarios for a run. Read the verdict and the depth of each check together.
For example, a release can deploy successfully while a NetworkPolicy
still permits forbidden traffic.

## Component map

```mermaid
flowchart TD
    Project["Chart project"] --> CI["CI templates"]
    Project --> Make["Make"]
    Project --> CLI["CLI"]
    CI --> Dispatch["Dispatcher"]
    Make -->|swarm| Dispatch
    CLI -->|run| Dispatch
    Dispatch -->|--run| Runner["Scenario runner"]
    CLI -->|test| Runner
    Runner --> Helm["Helm and Kubernetes"]
    Runner --> Checks["Assertions"]
    Runner --> Reports["Reports"]
    Reports --> Gate["CI aggregator"]
    Reports --> View["Dashboard"]
    Gate -->|refresh| View
```

- For a new project, follow [Test your own chart](../README.md#test-your-own-chart).
  Use `helm-testgrid-matrix test --suite pr-subset --no-fix` to run the suite
  without automatic edits. The CLI reads scenario results and returns its
  own exit code. It isolates each scenario by default.
- `make swarm` and `helm-testgrid-matrix run` write agent briefs. Each
  agent executes its assigned scenarios and returns a result file.
  Run `make aggregate PROJECT=<project> RUN=<run-id>` from the engine
  root after the agents finish. Use the same reports root for both steps.
- The [CI templates](ci-integration.md) run the dispatcher with `--run`,
  then call the aggregator. They need no agents.
- The runner also reads [packs](#scenario-packs) and the
  [values map](project-config.md#review-the-values-map) from the project.
  `helm-testgrid-matrix generate matrix` expands an optional
  [matrix declaration](project-config.md#matrix-declaration) into scenarios.

## Consumer contract

Keep the project config and the scenarios with the chart. Run
`helm-testgrid-matrix init` from the project root to scaffold this layout.
The command keeps existing scenarios and config. Add optional inputs later.

```text
project/
├── helm-testgrid-matrix.yaml     Project paths and suite filters
├── chart/                        Helm chart (or Chart.yaml at the root)
└── chart-test/
    ├── scenarios/                Scenario YAML, grouped in subdirectories
    ├── fixtures/                 Values files and manifests
    ├── assertions/               Scripts called by smoke-script
    ├── asserts/                  Optional type scripts and registry.yaml
    ├── packs/                    Optional capability and configuration packs
    ├── matrix.yaml               Optional axes, strategy and exclusions
    ├── values-map.yaml           Required when a scenario uses intents
    ├── versions.yaml             Optional version overrides
    └── reports/                  Generated evidence
```

The [project config](project-config.md) uses project-relative paths.
Version 2 supports `chart_dir`, `scenarios_dir`, additional local
`scenario_sources` and a `values_map` path. A scenario selects its chart
with `product.chart`. Keep reports out of the chart package. For a chart
at the root, exclude `chart-test/` and `helm-testgrid-matrix.yaml` in
`.helmignore`.

Use [`helm-testgrid-matrix generate matrix`](project-config.md#generate-matrix-scenarios)
to write scenarios under `chart-test/scenarios/generated/` by default.
Each scenario has one Kubernetes version, a capability reference, a
configuration reference and the `matrix` tag. Generation does not run the
scenarios. The runner rejects unresolved pack references before cluster setup.

### Scenario packs

A pack supplies inputs for one capability or configuration. The
[pack loader](../engine/testgrid/src/helm_testgrid_matrix/commands/pack_spec.py)
checks one pack at a time. For `ref: certificates/cert-manager` on the
`capabilities` axis, it looks for
`chart-test/packs/capabilities/certificates/cert-manager/pack.yaml`.
If the pack directory is absent, it uses the
[engine pack](../engine/packs/capabilities/certificates/cert-manager/pack.yaml).
An incomplete consumer pack stops validation. The loader never combines
files from the two directories.

The [pack schema](../engine/templates/pack.schema.json) requires four fields.

- `preinstall` lists Helm releases and raw manifests in order. Use `[]`
  for a pack without prerequisites. Keep addon values in the pack.
- `intents` maps product intents to scalar values. Use `{}` for no overrides.
  The [RBAC pack](../engine/packs/configurations/rbac/create/pack.yaml)
  requests `rbac.create`. The [sample chart](../examples/sample-product-chart/chart/values.yaml)
  also requires `serviceAccount.create: true` in the product values.
- `asserts` lists the required checks. In a preinstall or assertion, use
  `namespace: $product` to select the product namespace. A literal namespace
  stays fixed.
- `min_depth` sets the minimum for at least one check in the pack. Use
  `L2` or `L3`. For enforcement, set `enforcement: true` and `min_depth: L3`.
  The loader checks the [depth registry](#assertion-depth-ladder). A dynamic
  check cannot satisfy this minimum before execution.

Store local Helm values, raw manifests, policy fixtures and executable smoke scripts
under `fixtures/` in the pack directory. Use paths such as
`fixtures/cert-manager-values.yaml`. The loader rejects missing files,
symlinks and paths outside this directory. It does not fetch HTTPS manifests.

Use the [scenario sweep](../engine/scripts/sweep-scenarios.sh) to check the
combined prerequisites offline. The engine keeps `cluster.preinstall` first.
It then reads the two pack lists in the order they appear in the scenario.
It preserves the order of packs and of items in each pack, including raw
manifests. After it resolves `$product`, each Helm release name must be
unique in its namespace, including the product release. A conflict reports
both sources before any installation.

Use the following manifest with the sample chart and its
[values map](../examples/sample-product-chart/chart-test/values-map.yaml).
Both packs supply assertions. Use `sample-product` for the release so that
the chart gives the ServiceAccount the name that the RBAC check expects.
The default provider is `kind` when a scenario with pack references omits
`cluster`.

```yaml
id: certificates-and-rbac
product:
  chart: ./chart
  release: sample-product
  namespace: sample
  set: {serviceAccount.create: true}
capabilities: [{ref: certificates/cert-manager}]
configurations: [{ref: rbac/create}]
asserts: []
```

The [runner](../engine/scripts/run-scenario.sh) combines the pack intents
with `product.intents`. Repeated requests for one intent must have the same
type and value. The runner applies values files first, mapped intents next
and `product.set` last. An unknown intent stops the run. A declared
unsupported intent records a `SKIP` with the reason from the values map.
The [installer](../engine/scripts/apply-scenario.sh) uses the same rules for
pack scenarios. Use `--preinstall-only` to apply only the prerequisites.

Pack assertions run in declaration order before the scenario's own
assertions. Each pack result includes `asserts[].pack`, for example
`configurations/rbac/create`. The result points to the original manifest.
The replay bundle contains the expanded scenario, fixtures and resolved
overrides. Replay needs no pack directory or values map.

Scenarios without pack references still require `cluster` and at least one
assertion. The legacy `integration` and `capability` labels do not load packs.

### Suite selection

A suite matches **any** tag in its `tag_filter`. In the
[sample config](../examples/sample-product-chart/helm-testgrid-matrix.yaml),
`pr-subset` matches `pr-subset`, `nightly-full` matches `nightly`, and
`customer-replica` matches `customer-replica`. The
[minimal scenario](../examples/sample-product-chart/chart-test/scenarios/capability/minimal.yaml)
has the first two tags. A suite name alone does not add a tag.
The sample also defines `curated-live` for selected integration checks.
`max_minutes` is descriptive. The CI job sets its own timeout.

Preview the selection from the engine root without creating a cluster or
writing reports. Each output row gives the scenario ID and absolute path,
separated by a tab.

```bash
bash engine/scripts/dispatch-swarm.sh examples/sample-product-chart pr-subset --dry-run --porcelain
```

Dispatch excludes GKE, EKS and AKS by default. With `--include-cloud-native`,
`--run` records these providers as `AUTHORED` without executing them.

## Scenario lifecycle

The sequence shows the direct CI path for a local scenario. The CI job
calls [dispatch](../engine/scripts/dispatch-swarm.sh) once per suite.

```mermaid
sequenceDiagram
    participant CI as CI job
    participant D as Dispatch
    participant R as run-scenario
    participant A as Asserts
    participant F as Reports
    participant G as Aggregate
    participant V as Dashboard
    CI->>D: Select suite
    D->>F: Save suite snapshot
    loop Each local scenario
        D->>R: Run scenario
        R->>R: Resolve requested intents
        alt Declared unsupported intent
            R->>F: Record SKIP and all requested gaps
        else Intents resolved or absent
            R->>R: Preflight and prepare the cluster
            alt Upgrade requested
                R->>R: Install old chart and upgrade to product
            else Standard install
                R->>R: Install product
            end
            R->>A: Run checks
            A-->>R: Status, depth, detail
            opt Idempotency requested and checks passed
                R->>R: Reapply and compare release manifests
                R->>A: Repeat checks if unchanged
                A-->>R: Status, depth, detail
            end
            opt Rollback requested and checks passed
                R->>R: Restore revision 1
                R->>A: Repeat checks on the old release
                A-->>R: Status, depth, detail
            end
            R->>F: Write result.yaml
        end
        F-->>D: Scenario verdict
    end
    D-->>CI: Finish dispatch
    CI->>G: Check run
    F-->>G: Snapshot and results
    G->>F: Write CSV and lessons
    G->>V: Request refresh
    opt Chart gaps found during refresh
        V->>F: Save chart-gap recommendations
    end
    G-->>CI: Strict exit code
```

1. Dispatch saves `run-meta.yaml` and `scenarios-snapshot.yaml` under
   `$REPORTS_DIR/$RUN_ID/`. In a consumer project the default reports root
   is `chart-test/reports/`. Set `REPORTS_DIR` to use a different root.
   By default, dispatch runs local scenarios sequentially on
   separate clusters. With `--profile`, one kind cluster serves the run.
   Each scenario gets its own product namespace. Dispatch deletes the
   shared cluster on exit.
2. The [runner](../engine/scripts/run-scenario.sh) resolves paths and
   values. Later inputs override earlier ones in this order — chart defaults,
   `product.values` files in list order, mapped `product.intents`, then
   `product.set`. An unknown intent stops the run. If a requested intent
   is declared unsupported, the runner skips installation and records
   `SKIP`. The result lists each requested gap and its map reason under
   `unsupported_intents`. The CSV keeps the first reason.
   During a dashboard build, the engine writes one `chart-gap` entry per
   scenario and intent to `recommendations.json`. Read `detail` for the
   latest reason. For a known intent, `affected_objects` and the fix prompt
   name the resource kinds and values keys that the engine rule looks for.
   [Check the mapping](project-config.md#review-the-values-map)
   before changing the chart. A later `PASS` resolves open gaps.
3. The runner checks local chart values against the chart schema when
   present. It prepares the cluster, applies prerequisites, installs or
   upgrades the product and records [render drift](scenario-authoring.md#render-drift).
   Drift is diagnostic. A failed install or upgrade stops the scenario.
4. Each assertion reports a status. Any failed assertion fails the scenario.
   The optional [lifecycle steps](scenario-authoring.md#product-lifecycle)
   repeat the checks after an identical reapply and after rollback.
   A changed release manifest on reapply fails the scenario.
   A skipped assertion alone does not fail it. Inspect the individual
   results before claiming coverage.
5. Open `scenario-<id>-<timestamp>/result.yaml` for the status, duration
   and available failure details. The adjacent `artifacts/` directory holds
   logs, input copies and manifests as available. Keep credentials out of
   [copied fixtures](ci-integration.md#secrets). Early failures can leave
   partial evidence. The run-level summary tracks progress.

## Assertion depth ladder

```mermaid
flowchart BT
    R["L0 · Rendered field"]
    P["L1 · Live object"]
    S["L2 · Ready pods"]
    B["L3 · Policy enforced"]
    R --> P --> S --> B
```

L0 inspects a Helm render. L1 checks object presence in the cluster.
L2 checks operational state, such as pod readiness. L3 exercises behavior
through traffic or enforcement. Depth and status are independent.
A failed L3 check still records the attempted depth.

- The [registry](../engine/asserts/registry.yaml) declares each type's
  ceiling. The [sweep](../engine/scripts/sweep-scenarios.sh) validates
  scenarios, checks engine `# DEPTH:` headers and rejects types missing
  from the combined registry. Consumer entries take precedence.
- A rendered-only L1 check with no explicit depth records L0. A fixed
  type can report less than its ceiling. The dynamic `smoke-script`
  wrapper records a valid `ASSERTION_DEPTH` from the probe or leaves
  depth unset.
- For a policy test, pair `network-policy` (presence) with
  `network-policy-enforced` (traffic). See [authoring](scenario-authoring.md)
  for the fields and [assertions](../README.md#assertions) for examples.

## Strict CI exit contract

Dispatch can finish with exit 0 after a scenario fails.
[Aggregate](../engine/scripts/aggregate.sh) compares the snapshot with
the scenario or agent results. It writes `scenario-matrix.csv` and
`lessons-learned.md`, then attempts a dashboard refresh. A dashboard
build failure does not decide the scenario verdict.

| Evidence | Default aggregate decision |
|---|---|
| `PASS` or `SKIP` | Accept. Check the skip reason before counting coverage. |
| `AUTHORED` | Accept only for a snapshot provider of `gke`, `eks` or `aks`. |
| Missing result for a snapshot ID | Record `UNTESTED` and fail. |
| Malformed result YAML | Record `FAIL` at `result-parse`. An unreadable snapshot stops aggregation. |
| `FAIL`, `PARTIAL`, `INTERRUPTED`, unknown or empty status | Fail. |

One unexpected failing row gives exit 1. The `expected-fail` tag exempts
a scenario ID from that decision and keeps its row visible.
`CTS_AGGREGATE_STRICT_UNTESTED=0` allows missing results on a deliberate
subset rerun. `CTS_AGGREGATE_STRICT=0` disables status-based failure.
With `CTS_AGGREGATE_STRICT=0`, an unparseable `scenarios-snapshot.yaml`
still gives exit 1. A malformed `result.yaml` still gives a `FAIL` row
at `result-parse`, but the step exits 0. See
[CI integration](ci-integration.md#when-to-fail-the-ci-job).

## Vendored engine

The [generative skill](../engine/skills/helm-testgrid-matrix/SKILL.md)
ships its own engine. Copy the whole skill directory to keep scripts,
schemas and primers together. Maintainers edit the source under `engine/`
and regenerate `engine/skills/helm-testgrid-matrix/engine/` from the
repository root. The sync excludes skills, caches, build output and the
lockfile. Include the generated changes with the source changes.

```bash
bash engine/skills/helm-testgrid-matrix/scripts/sync-engine.sh
bash engine/skills/helm-testgrid-matrix/scripts/sync-engine.sh --check
```

## Delivery status

The [original workstreams](spec-universal-chart-matrix.md) described a
target. The table separates available behavior from remaining work.

| Workstream | Delivered | Deferred |
|---|---|---|
| WS1 · Composition | [Pack scenarios](#scenario-packs) with ordered preinstalls, typed intents, per-pack assertion results, replay and v1 compatibility. | — |
| WS2 · Values | [Draft maps and review](project-config.md#review-the-values-map), typed intent resolution, validation and chart-gap recommendations with explicit unsupported reasons. | — |
| WS3 · Assertions | Depth registry, structured results, typed checks, behavioral probes and minimum depth checks on pack declarations. | Verify the depth achieved when composed packs run. |
| WS4 · Matrix | [Matrix declarations](project-config.md#matrix-declaration), validation, exclusions and deterministic full and curated generation for each Kubernetes version. | Pairwise multi-pack generation and dashboard version coverage. |
| WS5 · Lifecycle | Values preflight, render drift, scenario duration and [upgrade, idempotency and rollback](scenario-authoring.md#product-lifecycle) with stubbed tests. | Live upgrade and rollback verification requires Docker. |
| WS6 · Onboarding | Config v2, project scaffolding, consumer primers and assertion overrides. | Generate a starter matrix and complete headless pack onboarding. |
| WS7 · Recommendations | Failure classification by stage, assertion type, depth and JSON detail, with a text fallback for unresolved causes. Deduplication, policy findings, advice for unsupported intents and staged chart fixes. Fix prompts carry the chart README, values schema, values map entries and assertion detail JSON. Chart-gap recommendations name the resource kinds and values keys that a known intent needs. | — |

The [Phase 2 history](phase-2-plan.md) records the original v2 delivery.
Typed assertions and strict aggregation with expected failures shipped.
Total duration is available. Phase timings, trend views, PR comments,
resource and cost profiles, and managed cluster provisioning remain deferred.
