# helm-testgrid-matrix

Swarm-test framework for product Helm charts. Validates a chart against
many customer-shaped cluster scenarios (preinstalled addons like
gatekeeper / cert-manager / istio, subchart combinations, cluster
flavors) on every PR / nightly / customer-regression.

Pattern lifted from the HIP-0025 swarm harness, generalized so any
product chart can plug in.

See the [current specification](docs/spec.md) for the component map,
scenario lifecycle, assertion depth ladder and CI exit rules.

## Choose an entry point

For the command-line interface, see [Test your own chart](#test-your-own-chart).

### v1 — Run existing scenarios with Make

From the engine repository root, run `make verify` to check prerequisites.
Use `make scenario SCENARIO=<path>` to run one scenario from a YAML file.
For a suite, `make swarm SUITE=pr-subset PROJECT=<project-directory>`
prepares a brief for each agent. The agents run the scenarios. See the
[sample chart commands](#quickstart-the-bundled-sample-chart).

### v2 — Generate scenarios with the `/helm-testgrid-matrix` skill

Load the [skill](engine/skills/helm-testgrid-matrix/SKILL.md) in your agent.
Keep the [full skill directory](engine/skills/helm-testgrid-matrix/) together
so the agent can use the bundled engine and integration primers. Start in
the directory that contains `Chart.yaml` and choose a prompt.

| Goal | Prompt | Effect |
|------|--------|--------|
| Preview coverage | `/helm-testgrid-matrix scan` | Lists candidate integrations from the chart templates. Writes no files and uses no cluster. |
| Generate one scenario | `/helm-testgrid-matrix new traefik --dry-run` | After review, writes the scenario, override values and any required probes. Skips the cluster run. |
| Test matching integrations | `/helm-testgrid-matrix test` | Generates and runs feasible local scenarios on isolated kind clusters without per-item prompts. Records cloud-only entries as untested. |

Before generation, the skill checks the chart against the selected
[integration primer](#integration-primers). If a required check fails,
the skill reports [`IMPOSSIBLE`](engine/skills/helm-testgrid-matrix/references/feasibility-discipline.md)
and skips that integration. Find generated scenarios in `chart-test/scenarios/`.
Omit `--dry-run` to run the Traefik scenario after review. Check the live
run's `result.yaml` for the verdict and the results of each required check.

## Test your own chart

Prerequisites:

- bash 4 or later (macOS ships bash 3.2; run `brew install bash`)
- A running Docker daemon
- kind, helm, kubectl, jq, and uv
- mikefarah yq 4.45.3 or later

The CLI prints its full name `helm-testgrid-matrix` in `--help` and in most
messages. The `Next:` lines use `htm`, so you can paste them. With the function
below, you type `htm`. In the examples, `htm` means
`uv run --project <engine-clone>/engine/testgrid helm-testgrid-matrix`.
To define `htm` in your shell, replace `<engine-clone>` with the absolute path
of your clone (a relative path stops working after you use `cd`). Then run this
line:

```bash
htm() { uv run --project <engine-clone>/engine/testgrid helm-testgrid-matrix "$@"; }
```

The first `htm` call creates a uv virtual environment. This can take some
seconds.

To check the prerequisites, run this command:

```bash
htm doctor
```

On a host that has kind and k3d, it prints these two lines:
`OK: engine scripts present at <engine-clone>/engine/scripts/`
`OK: all required tools are installed (kubectl, helm, yq, jq). Cluster providers found: kind, k3d.`
The provider list shows only the providers that are installed on your host.

**Path A: check one chart (about 2 minutes, no project files).** Write a
`success.yaml` that lists your test scripts. Then run `check`:

```bash
htm check ./my-chart -f values.yaml --success success.yaml
```

Exit code 0 means PASS. `check` writes its reports to `reports/` in the current
directory. Pass `--reports-dir` to change this. If you run `check` inside the chart
directory, keep the reports out of the chart, or `helm package` ships them. See
[`docs/byo-chart-check.md`](docs/byo-chart-check.md) for the manifest format and
the script environment.

**Path B: a project with scenarios.**

```bash
git clone https://github.com/caretak3r/helm-testgrid-matrix.git   # the engine
cd my-chart-repo                                   # your chart project
htm init                                           # creates helm-testgrid-matrix.yaml and chart-test/
htm test --suite pr-subset --no-fix
```

`init` finds `Chart.yaml` at the project root or in `chart/`. It preserves
existing configs and scenarios. In a new project, it creates one `minimal`
scenario tagged `pr-subset` and `nightly`.
When the chart is at the project root, `init` also adds `chart-test/` and
`helm-testgrid-matrix.yaml` to the chart `.helmignore`.
`test` finds the project from the current directory. If that directory has no
`helm-testgrid-matrix.yaml`, `test` checks each parent directory. To override
this search, pass `--project-dir` or set `PROJECT_DIR`.

**Where the results go.** Each run writes
`chart-test/reports/run-<UTC YYYYmmdd-HHMMSS>-test/` in the project. To use
another directory, pass `--reports-dir` or set `REPORTS_DIR`. The run
directory holds:

```
run-20261216-101500-test/
├── run-meta.yaml                    # run_id, timestamp_utc, num_agents, suite, cluster_provider, project: {name, dir (path below the git top-level)}
└── scenario-<id>-<timestamp>/
    └── result.yaml                  # one per scenario; its status line is the verdict
```

Only the `result.yaml` file decides PASS.

The time in each run directory name and each scenario directory name is UTC.
The name has no zone mark. Directories that an older version wrote can have a
local time in the name.

**Exit codes of `test`.**

- `0`: each final verdict is PASS, SKIP or cloud AUTHORED, or the
  scenario has an `expected-fail` exemption.
- `1`: at least one unexpected failure remains. Read the `result.yaml` files.
  Exit code 1 also means no scenarios were found, the suite is not defined,
  or the prerequisite check failed.
- `2`: project or usage error. `test`, `run`, `fix`, `new`, and `list` exit
  with 2 when they find no `helm-testgrid-matrix.yaml`. `init` exits with 2
  when it finds no `Chart.yaml`.

**Chart at the project root.** `init` adds `chart-test/` and
`helm-testgrid-matrix.yaml` to `.helmignore`. If you make the project files
by hand, add these two entries yourself. If you do not, Helm packs the reports
into the release.

**Add a scenario.** `htm new <category>/<integration>` makes a scenario, a
values fixture, and a probe stub. Example: `htm new ingress-controllers/traefik`.
The stub fails until you write the probe. It prints:
`FAIL: traefik-smoke.sh is a scaffold stub. Write the probe before you run this scenario.`

`htm list integrations` prints one `category/integration` name on each line.
`htm new` takes the same name. For example, the line
`ingress-controllers/kong` gives `htm new ingress-controllers/kong`.

`new` tags the scenario `pr-subset`. After you write the probe, run the same
command as in Path B. It runs every `pr-subset` scenario, with the new one:

```bash
htm test --suite pr-subset --no-fix
```

For the `helm-testgrid-matrix.yaml` keys, read
[`docs/project-config.md`](docs/project-config.md). To write more
scenarios, read [`docs/scenario-authoring.md`](docs/scenario-authoring.md).

## How it works

```
consumer chart repo                 helm-testgrid-matrix engine
├── helm-testgrid-matrix.yaml  ──▶  └── engine/
└── chart-test/                         ├── scripts/    (cluster lifecycle, scenario runner, dispatch, dashboard, benchmark)
    ├── scenarios/                      ├── asserts/    (registered assertion scripts)
    ├── fixtures/*.yaml                 ├── packs/      (capability and configuration packs)
    ├── assertions/*.sh                 ├── defaults/   (default tool versions)
    ├── packs/                          ├── templates/  (scenario schema, agent-brief, CI)
    ├── matrix.yaml                     ├── skills/     (/helm-testgrid-matrix + /helm-swarm-test)
    └── values-map.yaml                 └── testgrid/   (dashboard, catalog, support matrix)
```

A **scenario** is one YAML file declaring: cluster shape + preinstalled
addons + product chart values + assertions + suite tags. Scenarios live
in the consumer chart repo, versioned with the chart they protect.

A **suite** selects scenarios that match at least one tag in its
[`tag_filter`](docs/spec.md#suite-selection).
For example, the sample `nightly-full` suite selects the tag `nightly`.
The [CI templates](docs/ci-integration.md) choose a suite per trigger.

## Engine

`engine/scripts/` provides the full swarm lifecycle:

| Script | Purpose |
|--------|---------|
| `cluster-up.sh` | Create a kind, minikube or k3d cluster with the required `helm-testgrid-matrix-*` name prefix |
| `cluster-down.sh` | Idempotent teardown -- safe to re-run on already-removed clusters |
| `apply-scenario.sh` | Apply a single scenario to a live cluster |
| `run-scenario.sh` | Execute scenario + assertions, produce artifact bundle |
| `dispatch-swarm.sh` | Write agent briefs, preview with `--dry-run` or execute sequentially with `--run`. Add `--profile` to share a kind cluster; it enables the addons that the scenarios preinstall (`--no-derive-addons` turns this off). Use `--include-cloud-native` to include authored cloud entries. |
| `build-dashboard.sh` | Generate the static HTML dashboard |
| `aggregate.sh` | Compare results with one run's snapshot, write CSV and lessons, request a dashboard refresh and enforce the [strict exit rules](docs/spec.md#strict-ci-exit-contract) |
| `benchmark-scenarios.sh` | Per-feature regression tracking |
| `sweep-scenarios.sh` | Validate scenario files, v2 project configs, values maps and assertion depths without running scenarios |
| `orphan-audit.sh` | Detect leaked clusters and artifacts |

Artifact bundles include `scenario.yaml`, `applied-overrides.yaml`,
`fixtures/`, `manifests/`, and `versions.json`. Scenarios that receive
SIGINT record `INTERRUPTED` status rather than leaving a stale `RUNNING`
entry. Both raw manifest and Helm-based preinstall are supported.

## Packs, values map and matrix

A **pack** supplies the inputs for one capability or one configuration.
Engine packs sit in `engine/packs/<axis>/<category>/<name>/pack.yaml`. The
axes are `capabilities` and `configurations`. A scenario lists packs under
these two keys. Each `pack.yaml` must set `preinstall`, `intents`,
`min_depth` (`L2` or `L3`) and `asserts`. A consumer pack in
`chart-test/packs/<axis>/<ref>/pack.yaml` wins over the engine pack. The
loader never mixes files from the two. See
[Scenario packs](docs/spec.md#scenario-packs).

The **values map** `chart-test/values-map.yaml` ties each pack intent to a
chart values path. `init` writes a draft for nine intents and keeps
ambiguous paths `unsupported` until you confirm them. If the map lacks an
intent, the runner stops before it makes a cluster. If the map declares the
intent `unsupported`, the runner records SKIP with the reason. See
[Review the values map](docs/project-config.md#review-the-values-map).

The **matrix** `chart-test/matrix.yaml` is optional.
`helm-testgrid-matrix generate matrix` expands it into scenario files in
`chart-test/scenarios/generated/`. The strategies are `pairwise` (default),
`full`, and `curated`. See
[Matrix declaration](docs/project-config.md#matrix-declaration).

## Assertions

The [engine registry](engine/asserts/registry.yaml) declares 36 assertion
types. Run `yq 'length' engine/asserts/registry.yaml` to check the count.

| Category | Assertions |
|----------|-----------|
| Render-only (L0) | no-plaintext-secrets |
| Presence (L1) | helm-status-deployed, labels-present, annotations-present, scheme-enforced, rbac-objects, security-context, network-policy, resources-present, imagepullsecrets-present, serviceaccount-annotations, scheduling-present, priority-class-present, probes-present, volume-mounts-present, pdb-present, hpa-present, init-containers, host-network, lifecycle-hooks, dns-config |
| Operational state (L2) | pods-ready, qos-class-enforced, service-reachable |
| Behavior (L3) | network-policy-enforced, mesh-mtls-enforced, tls-cert-valid, ingress-routes-traffic, gateway-routes-traffic, grpc-routes-traffic, tcp-routes-traffic, tls-passthrough-routes-traffic, pdb-disruption, policy-denies-violation, rbac-effective, scheduled-on-target |
| Probe reports depth (dynamic) | smoke-script |

`no-plaintext-secrets` renders the product chart and fails on a PEM, PGP or base64 private key, a rendered `Secret` with data, a URL with a password, or a secret-named key with a literal value in the product values, `product.set` or any listed fixture file. A reference to a Secret (`passwordSecret: name`) and a `<PLACEHOLDER>` are not findings. `allow` takes exact finding paths or `*` globs. It needs no cluster. Use it with the Secret-store scenarios (`security-external-secrets-live`, `security-secrets-store-csi-live`) to prove the chart never holds the secret.

The sample chart also has [consumer probes](examples/sample-product-chart/chart-test/assertions/)
for individual integrations.

| Category | Sample consumer assertions |
|----------|-----------|
| Certificates | cert-manager, manual-tls, mounted-tls |
| CNI | cilium-ebpf, cilium-ingress, cilium-network-policy |
| Ingress controllers | traefik, nginx-ingress, contour |
| Gateway API | envoy-gateway, istio-gateway-api, contour-gateway-api, nginx-gateway-fabric, cilium-gateway-api |
| Service mesh | istio-service-mesh, istio-ingress-gateway, linkerd |
| Policy | opa-gatekeeper, kyverno |

Some sample TLS fixtures use `REPLACE_AT_RUNTIME` placeholders. The
corresponding probes generate certificates during the run.

### Assertion depth taxonomy (L0–L3)

The registry sets the maximum depth for each fixed type. A rendered-only
check can record L0 even when its registry entry says L1.

| Depth | Meaning |
|-------|---------|
| L0 | Render-only / static analysis of `helm template` output; no live cluster needed |
| L1 | Presence / static-live: queries the live Kubernetes API for object presence, without checking behavioral semantics |
| L2 | Readiness / exec: validates objects are in their intended operational state (readiness, connectivity, process execution) |
| L3 | Behavioral / traffic / enforcement: exercises real traffic and proves actual behavior beyond mere presence |

A `smoke-script` assert has no fixed depth in the registry. Its depth is the one
the probe reports with a line `ASSERTION_DEPTH: L0|L1|L2|L3` in its output. A
probe that prints no such line records no depth.
A failed check keeps its depth level: the depth is the level of the check that
ran, and the status tells if it passed.

A pack sets `min_depth` to `L2` or `L3`. At least one required assertion of
the pack must reach that depth in the merged registry. The full ladder is in
[Assertion depth ladder](docs/spec.md#assertion-depth-ladder).

Each engine assertion script carries a `# DEPTH: Lx` or `# DEPTH: dynamic`
header that must match its registry entry. `engine/scripts/sweep-scenarios.sh` enforces this
header/registry consistency (and blocks scenarios that reference an
assert type with no declared depth) alongside JSON-schema validation.

### Behavioral (L3) assertions

L3 checks exercise behavior. Check each result for a **SKIP** before
you claim that a platform capability works.

- `network-policy-enforced` — denied traffic is actually blocked while the allowed path still works
- `mesh-mtls-enforced` — STRICT mTLS is negotiated and plaintext is rejected (verified via Envoy / ztunnel / pilot-agent evidence)
- `tls-cert-valid` — a real certificate is served, valid, with SAN matching the host
- `ingress-routes-traffic` — a request through the Ingress returns the expected response (fails on 503/404)
- `gateway-routes-traffic` — a Gateway API route serves traffic through the data plane
- `grpc-routes-traffic`, `tcp-routes-traffic` and `tls-passthrough-routes-traffic` check the corresponding Gateway protocols
- `pdb-disruption` evicts one pod and checks disruption budget enforcement on an isolated cluster
- `graceful-drain` rolling-restarts one Deployment under load through its Service and checks zero failed requests and that each old pod stays Terminating for its preStop drain, on an isolated cluster (limit: a pod that ignores SIGTERM and keeps serving until SIGKILL also passes)
- `metrics-scrapeable` scrapes a Service the way Prometheus does and checks the Prometheus text format and the metric names; `servicemonitor-scraped` checks that a ServiceMonitor selector matches a Service and that Prometheus lists its targets as up
- `otlp-export` posts OTLP traces and metrics to a collector Service and checks its accepted and exported counters and its debug log
- `policy-denies-violation` — the admission policy actually denies a violating object and admits a compliant one
- `rbac-effective` — `kubectl auth can-i` confirms permissions are granted **and** bounded (an out-of-scope action returns "no")
- `scheduled-on-target` — pods actually land on the targeted node

### New capability (config) assertions

These follow the capability-assert shape (`namespace` + `expect_present`
+ `source` + type-specific knobs) with positive **and** negative
coverage:

- `probes-present` checks probe configuration and can wait for live pods to become Ready
- `volume-mounts-present` checks backing volumes and can inspect the live mount path
- `pdb-present` (L1; Kubernetes selector semantics)
- `hpa-present` checks the release workload, `scaleTargetRef` and replica limits
- `init-containers`, `host-network` (hostNetwork / hostPort), `lifecycle-hooks` (preStop/postStart), `dns-config` (dnsPolicy/dnsConfig)

Capability detection for standard Ingress, NetworkPolicy, and
ValidatingAdmissionPolicy uses `kubectl api-resources` / API-group
lookups (these are built-in API resources, **not** CRDs), avoiding false
SKIPs from a `kubectl get crd` check.

### Structured assertion output contract

Asserts may print `ASSERTION_RESULT: PASS|FAIL|SKIP` and an optional
`ASSERTION_DETAIL: <single-line JSON>` on their own lines.
`run-scenario.sh` uses the **last** `ASSERTION_RESULT:` line
(line-prefix match, whitespace-tolerant); when absent it falls back to
exit-code semantics (0 = PASS, non-zero = FAIL). `result.yaml` now
additively records `depth_level` per assert plus an optional detail
block — all changes are backward-compatible.

**SKIP is a first-class, non-failing status.** It flows end-to-end:
`run-scenario.sh` (a SKIP does not fail the scenario; a FAIL still
dominates a PASS/SKIP/FAIL mix), `dispatch-swarm.sh` (tallies SKIP
distinctly from INTERRUPTED), and the Python collector
`engine/testgrid/src/testgrid/collect.py` (SKIP is a known status,
never normalized to UNKNOWN, and preserved in `status_counts`).

### Consumer pluggability

Engine asserts and the depth registry are extensible per consumer
project, with the consumer winning on conflict:

- **Assert resolver** — a project's `chart-test/asserts/<type>.sh` (if present and executable) overrides the engine assert; consumer-only NEW types resolve and run; engine asserts are the fallback
- **Registry layering** — a project `chart-test/asserts/registry.yaml` layers over the engine registry, and sweep depth enforcement consults the merged registry
- **Lint gate** — `engine/scripts/check-custom-assertions.sh` (wired into the `verify.sh` lint gate, fail-closed) validates consumer asserts: executable bit, valid `# DEPTH:` header, type declared in a registry, and header depth matching the registry
- **Pack layering** — a project `chart-test/packs/<axis>/<ref>/pack.yaml` wins over the engine pack with the same reference; the loader never mixes files from the two
- **Primer/template layering** — consumer-provided primers layer over engine defaults in the CLI (`new_cmd.py`), with the consumer winning

## Dashboard

`engine/testgrid/` -- Python (Jinja2 + Typer) static HTML dashboard
served via `helm-testgrid-matrix dashboard`. Consistent top nav bar on all
pages (Home, Matrix, Runs, Recommendations, Versions).

**Home page** — shows the latest run, open recommendations, current
catalog failures and the five most recent runs. Home and Support Matrix
show the same pass rate. It counts the scenarios whose latest result is
PASS and divides by all catalog scenarios, including authored-only ones.

**Support Matrix page** — compare the latest result for each scenario
with the five most recent runs. The grid lists current failures first.
Search by name or ID, or filter by latest status and tier. Cloud scenarios
marked AUTHORED do not count toward pass or fail totals. This repo never
applies them to a real cloud.

**Run History page** — lists all test runs with links to detail pages.

**Run Detail pages** — per-run view with scenario results and version
info.

**Recommendations page** — shows Open and In Progress items first.
Expand Fixed or Dismissed to review past items. Filter by status,
category or severity. Copy a fix command to run it in your local project.
Dismiss hides an item until you restore it or reload the page. It does
not change the saved report.

**Versions page** — shows engine defaults, project overrides and any
read-only CNI version pins. If the build cannot load the configuration,
the page shows the reason and a recovery step. The static dashboard
cannot save edits. Change the project file and rebuild the dashboard.

**Run profile page** — pick a preset and toggle addons. The page checks the
selection with the rules in `engine/profiles/*.yaml` (the same files
`dispatch-swarm.sh --profile` reads) and prints the exact `dispatch-swarm.sh
--profile … --addons …` command to copy. It does not start a run. The
manifests declare no pod or memory figures, so the page shows the footprint as
"not declared". Run History and Run Detail show a profile badge and addon
badges for runs whose `run-meta.yaml` records `cluster_profile`.

General dashboard features:

- Variant grouping across scenario runs
- Status breakdown (pass / fail / skipped / interrupted)
- Artifact links per scenario
- XSS-safe rendering (auto-escaping)
- Deterministic rebuilds (a file is rewritten only when its content changes)
- Multi-run aggregation
- Live `--watch` mode with automatic rebuilds
- `--serve` flag for HTTP serving
- Curated-live suite support

## Scan chart policies before cluster startup

Run this optional gate from a chart project. Install Helm,
[Kyverno CLI v1.13.x](engine/policies/kyverno/README.md) and
[Gator v3.17.x](engine/policies/gatekeeper/README.md).
Only the second command needs a cluster provider.

```bash
htm scan-policies --profile restricted && htm test --suite pr-subset --no-fix
```

`scan-policies` renders the local chart once with `helm template`. Both
tools check the same objects against the selected Pod Security profile
(`baseline` by default) and the bundled best practices. The scan excludes
admission-only policies. It does not test live enforcement. Use `--chart`
to override the project chart, `--namespace` to set the Helm namespace
and repeated `-f` options to apply local values files in order. The scan
checks only this render. It does not read scenario overrides.
If a template omits the object's namespace, the Kyverno namespace check
can report `default` even when you set `--namespace`.

Exit 0 means no violations. Exit 1 means a policy violation. Exit 2 means
the scan could not finish. A completed scan prints JSON and updates the
Recommendations page under `chart-test/reports/dist`. Use `--reports-dir`
to select another reports root. For a chart at the project root, keep
reports outside the chart or exclude them from the Helm package.

Correct policy findings in the chart and repeat the scan with the same
chart, profile, namespace and values file paths. The dashboard's scenario
FIX command cannot rerun a policy scan. Dismissing a recommendation does
not change the gate result.

## Recommendations Engine

`engine/testgrid/src/testgrid/recommendations.py` scans FAIL results
from test runs and:

- Auto-classifies failures into categories: chart-fix, infrastructure,
  gap-probe, unclassified (the catch-all: no rule matched the failure)
- Assigns severity (high / medium / low)
- Deduplicates across runs
- Generates fix prompts for LLM-driven chart fixes
- Persists to `reports/recommendations.json`

## Fix Workflow

`helm-testgrid-matrix fix <rec-id>` drives LLM-powered chart fixes:

1. Reads `.fix-prompt.json` for the recommendation
2. Invokes `CTS_LLM_CMD` with the fix prompt
3. Checks allowed paths, stages the edits and checks chart renders and
   new privileges. With `--require-approval`, stops for review (exit 30).
4. Promotes accepted edits and reruns the scenario
5. Updates recommendation status (fixed / open)
6. Appends history to `history.json`
7. Rebuilds the dashboard

## Agentic Test Loop

`helm-testgrid-matrix test` runs the entire lifecycle against **any** chart
as a single command, reusing the engine scripts, recommendations
engine, fix workflow, and dashboard builder:

1. `verify` preflight — aborts (non-zero, no cluster) if it fails
2. Discover scenarios (filtered by `--suite`, or all)
3. `cluster-up` with a validated `helm-testgrid-matrix-*` cluster name
   (`CLUSTER_NAME` in the environment is the default name). By default
   (`--isolate`), each scenario run and each fix re-run gets its own new
   cluster: `cluster-up` before the run, `cluster-down` after it, also
   when the run fails. A result cannot depend on an earlier scenario. This
   is slower by one cluster creation per run. `test --shared-cluster` runs
   all scenarios faster on one cluster, with weaker isolation because state
   can leak between scenarios. `dispatch-swarm.sh <project> <suite> N <run-id> --run`
   creates a fresh cluster for each scenario. Both commands use the named
   suite's `tag_filter`, and dispatch also excludes cloud scenarios by default.
4. Run each scenario in catalog order; a FAIL never aborts the matrix
5. For each FAIL (unless `--no-fix`): a bounded fix sub-loop
   (`--max-fix-attempts`) drives `CTS_LLM_CMD` to apply a
   chart-directory-only edit, then re-runs that scenario
6. Progressive dashboard rebuilds every `--rebuild-interval` scenarios,
   plus a final rebuild
7. Prints a summary (total / pass / fail / fixed / open / dashboard path)
8. Tears the cluster down in a `finally` block (unless `--keep-cluster`),
   so it cleans up on success, error, or interruption. With `--keep-cluster`,
   only the cluster of the last scenario stays. With `--shared-cluster` and
   `--keep-cluster`, the shared cluster stays.

`--no-fix` guarantees zero `CTS_LLM_CMD` invocations (report-only).

### `/helm-swarm-test` skill

`engine/skills/helm-swarm-test/` is a portable, LLM-agnostic skill
(`SKILL.md` + `command.md`) that wraps `helm-testgrid-matrix test` for any
agentic harness (Droid, Claude Code, opencode, gemini). It is
chart-agnostic — the target chart is resolved via `helm-testgrid-matrix.yaml`
/ `--project-dir` / `PROJECT_DIR` — and documents two modes:

- **Interactive (agent-as-LLM):** run `helm-testgrid-matrix test --no-fix
  --keep-cluster`, then the agent reads each open chart-fix
  recommendation, applies a chart-directory-only edit with its own file
  tools, re-runs the scenario, and rebuilds the dashboard.
- **Headless / CI:** set `CTS_LLM_CMD` to a non-interactive agent
  invocation and run `helm-testgrid-matrix test` so the CLI auto-fixes with
  no human in the loop.

`command.md` is self-contained and copyable into any tool's commands
directory with no machine-specific paths.

## Version Management

`engine/defaults/versions.yaml` + `engine/testgrid/src/testgrid/versions.py`:

- Engine-level defaults with project-level overrides
- 5 sections: kubernetes, cli_tools, preinstalls, product, cloud
- Deep merge (project values win over engine defaults)
- JSON schema validation
- The version editor writes only to the project file. Static builds cannot save changes.
- Version history logging

The project override
`examples/sample-product-chart/chart-test/versions.yaml` pins
`kubernetes.kind: v1.36.1`, with workload images bumped to
`nginx:1.29-alpine` and `quay.io/curl/curl:8.20.0`. Engine defaults in
`engine/defaults/versions.yaml` remain read-only.

## Catalog + Support Matrix

`engine/testgrid/` includes `catalog.py` (`generate_catalog`,
`catalog_to_yaml`) for deterministic YAML catalog generation and renders
`support-matrix.html` with one row per catalog scenario. Expand a row
to see its integration, scenario YAML and any applied overrides.
The catalog provides a single source of
truth for which scenarios exist and which integrations they exercise.

## CLI

`helm-testgrid-matrix` Typer-based CLI with subcommands:

| Command | Description |
|---------|-------------|
| `scan-policies` | [Check a local Helm render with Kyverno and Gator](#scan-chart-policies-before-cluster-startup). No cluster required. |
| `check` | Run a chart with your values and test scripts, then report pass or fail. Needs `--success FILE`. Flags: `-f/--values`, `--release`, `--namespace`, `--k8s-version`, `--keep-cluster`, `--reports-dir`. See [`docs/byo-chart-check.md`](docs/byo-chart-check.md) |
| `init` | Create `helm-testgrid-matrix.yaml`, a draft `chart-test/values-map.yaml` and a `chart-test/` skeleton in a chart project. Flags: `--project-dir`, `--chart`. Update `.helmignore` for a chart at the project root. |
| `doctor` | Check that kubectl, helm, yq, jq and kind or k3d are installed. Needs no project and makes no cluster. |
| `run` | Prepare agent briefs for `--scenario`, `--integration`, `--suite` or `--all`. Use `test` to execute scenarios directly. |
| `test` | Agentic full-matrix loop: verify → discover → run every scenario (each run makes its cluster with the scenario `cluster.provider`) → auto-fix FAILs in-flight (bounded) → progressive dashboard rebuilds → summary → teardown. Flags: `--suite`, `--max-fix-attempts` (default 2), `--no-fix`, `--rebuild-interval` (default 5), `--parallelism` (default 1), `--cluster-name` (default `CLUSTER_NAME` env, else `helm-testgrid-matrix-default`), `--keep-cluster`, `--isolate/--shared-cluster` (default `--isolate`: one new cluster per scenario run), `--project-dir`, `--reports-dir` |
| `dashboard` | Build and serve dashboard with `--reports-dir`, `--project-dir`, `--watch`, `--interval`, `--serve`, `--port`; pages: Home, Getting Started, Support Matrix, Run History, Run Detail, Recommendations, Versions |
| `new <category>/<integration>` | Scaffold fixture + scenario + smoke script from templates |
| `list integrations` | Discover available integration primers |
| `list variants` | Discover available scenarios |
| `generate pick` | Non-interactive scenario selector (`--category`, `--integration`) |
| `generate matrix` | Expand `chart-test/matrix.yaml` into scenarios with the `pairwise` (default), `full`, or `curated` strategy. Flag: `--project-dir` |
| `generate author` | LLM-driven scenario authoring (requires `CTS_LLM_CMD`) |
| `generate explore` | Iterative LLM exploration loop |
| `fix <rec-id>` | Apply LLM-driven fix to a recommendation (read prompt → invoke LLM → apply change → re-run scenario → update status → rebuild dashboard) |

## Sample chart

`examples/sample-product-chart/` is a 3-tier "stellarium" observatory
chart (skywatcher / scope / darkroom) with feature flags for ingress,
gateway route, mesh injection, and policy compliance labels. Used for
framework dogfood and CI.

The [sample scenarios](examples/sample-product-chart/chart-test/scenarios/)
span 12 category subdirectories: capability/,
certificates/, cloud-native/, cni/, gateway-api/, ingress-controllers/,
networking/, observability/, policy/, security/, service-mesh/, storage/.
Cloud-native scenarios use tier=authored-only
for EKS/AKS/GKE and appear as AUTHORED on the matrix (excluded from
pass/fail totals; never applied to real cloud from this repo). All
scenarios validate against `engine/templates/scenario.schema.json`.

## Integration primers

`engine/skills/helm-testgrid-matrix/references/integrations/` provides
reference documentation organized by category:

```
references/integrations/
├── certificates/
├── cni/
│   └── cilium.md
├── cloud-native/
├── gateway-api/
├── ingress-controllers/
├── networking/
│   └── ingress-lb/       (AWS LB, Azure LB, GCP LB cloud-authored primers)
├── observability/
├── policy/
├── security/
├── service-mesh/
└── storage/
    ├── local/            (local-path provisioner)
    └── csi/              (AWS EBS CSI, Azure Disk/File CSI, GCP PD CSI cloud-authored primers)
```

Each primer covers: What / When / How / Credential prerequisites /
Cluster prerequisites / Variants / Assertions / Known gotchas.

## Authoring kit

`helm-testgrid-matrix new <category>/<integration>` scaffolds a new scenario
directory with fixture YAML, scenario YAML, and smoke assertion script
from templates, so adding coverage for a new integration is a single
command.

## Quickstart: the bundled sample chart

These commands drive `examples/sample-product-chart/`, not your chart. To
test your own chart, read [Test your own chart](#test-your-own-chart).

```bash
make verify                                  # preflight: kind/k3d, kubectl, helm, yq
make scenario SCENARIO=examples/sample-product-chart/chart-test/scenarios/capability/minimal.yaml
make swarm SUITE=pr-subset PROJECT=examples/sample-product-chart
```

`make swarm` does not run scenarios. It writes one brief per agent
to `chart-test/reports/<run-id>/agent-N/brief.md` in the project. Have
each agent run its scenarios and save its `result.yaml` beside its brief.
Then run `make aggregate RUN=<run-id>` to merge the results. To run the
suite without agents, use [`helm-testgrid-matrix test`](#cli-usage).

Set `PROJECT_DIR` to the absolute path of the sample project to rebuild
the dashboard from its reports.

```bash
PROJECT_DIR="$PWD/examples/sample-product-chart" make dashboard
```

## Migrating from chart-test-swarm

The project was renamed from `chart-test-swarm` to `helm-testgrid-matrix`.
Four things changed:

- **Config:** `chart-test-swarm.yaml` → `helm-testgrid-matrix.yaml`. Run
  `mv chart-test-swarm.yaml helm-testgrid-matrix.yaml` at your chart repo
  root; dispatch prints this hint when it finds only the old file.
- **CLI entry point:** `chart-test-swarm` → `helm-testgrid-matrix`
  (`engine/testgrid/pyproject.toml` `[project.scripts]`).
- **Cluster/container prefix:** `chart-test-swarm-*` → `helm-testgrid-matrix-*`.
  `engine/scripts/orphan-audit.sh` reports leftover old-prefix clusters; run
  `engine/scripts/orphan-audit.sh --fix` once after upgrading.
- **CI templates:** re-copy from `engine/templates/ci/` and reset
  `ENGINE_REPO`/`ENGINE_REF` (see `docs/ci-integration.md`).

## CLI usage

```bash
# Prepare agent briefs for one scenario
helm-testgrid-matrix run --scenario <path>

# Prepare briefs for one integration
helm-testgrid-matrix run --integration <name>

# Prepare briefs for the local scenarios
helm-testgrid-matrix run --all --backend kind

# Agentic full-matrix loop against any chart (verify → up → run → fix → dashboard → teardown)
helm-testgrid-matrix test --project-dir examples/sample-product-chart --suite pr-subset

# Report-only matrix run, keep the cluster up for inspection
helm-testgrid-matrix test --no-fix --keep-cluster

# Build and watch dashboard (rebuilds every 30s)
helm-testgrid-matrix dashboard --watch --interval 30

# Serve dashboard on port 8080
helm-testgrid-matrix dashboard --serve --port 8080

# Apply LLM-driven fix to a recommendation
helm-testgrid-matrix fix <rec-id>

# Scaffold a new scenario
helm-testgrid-matrix new policy/kyverno

# List available integration primers
helm-testgrid-matrix list integrations

# Non-interactive scenario selection
helm-testgrid-matrix generate pick --category certificates --integration cert-manager
```

## Build and test

```bash
# Install Python dependencies
uv sync --directory engine/testgrid

# Shell tests (bats). Tests that create real kind clusters (curated-live-dispatch.bats)
# skip unless CTS_BATS_REAL_CLUSTERS=1 is set; CI runs that file in its own step.
bats engine/scripts/tests engine/asserts/tests

# Python tests (pytest)
uv run --directory engine/testgrid pytest -n 2

# Type checking
uv run --directory engine/testgrid mypy src/testgrid src/helm_testgrid_matrix

# Python linting
uv run --directory engine/testgrid ruff check src/testgrid src/helm_testgrid_matrix

# Shell linting
shellcheck engine/scripts/*.sh engine/scripts/lib/*.sh engine/asserts/*.sh engine/skills/helm-testgrid-matrix/scripts/*.sh init.sh

# Chart linting
helm lint examples/sample-product-chart/chart
```

Test suite: 1000+ bats tests (engine scripts + asserts), 1000+ pytest
tests, mypy --strict, ruff, shellcheck, yamllint, helm lint.

## Layout

| Path | Role |
|------|------|
| `engine/scripts/` | swarm engine (cluster lifecycle, scenario runner, dispatch, dashboard, benchmark) |
| `engine/asserts/` | [Built-in assertion types and their depth registry](engine/asserts/registry.yaml) |
| `engine/templates/` | scenario JSON Schema, agent-brief template, CI workflow templates |
| `engine/skills/` | integration primers, the generative `/helm-testgrid-matrix` skill and the `/helm-swarm-test` CLI wrapper |
| `engine/testgrid/` | dashboard (Python + Jinja2 + Typer), catalog, support-matrix renderer |
| `examples/sample-product-chart/` | working consumer chart used for framework dogfood + CI |
| `docs/` | [Current specification](docs/spec.md), scenario authoring, CI integration, customer-scenario playbook, BYO chart check |
