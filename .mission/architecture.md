# Chart-Test-Swarm Architecture

This document is the authoritative architectural design for the mission. Workers and validators MUST treat this as the canonical source of structural truth. If a worker discovers a real-world conflict with this document, they must return to the orchestrator rather than silently diverging.

---

## 1. Goals and Constraints

**Goal:** A pluggable testgrid that exercises any Helm chart against a matrix of Kubernetes ecosystem integrations (certificates, ingress, gateway-API, mesh, policy) on local backends (kind, minikube), with cloud-platform scenarios authored as ready-to-ship YAMLs. Reports are auditable artifact bundles. An LLM-driven generator discovers novel variants.

**Hard constraints:**
- Cluster names MUST be prefixed `helm-testgrid-matrix-`. Anything without that prefix is off-limits.
- Cloud-native scenarios (Milestone 8) are AUTHORED ONLY — no `kubectl apply` against real GKE/AKS/EKS from this repo.
- Reports are immutable once written; multiple runs accumulate side-by-side under `reports/run-*`.
- Every scenario card on the dashboard MUST link to its applied artifacts (scenario YAML, overrides, fixtures, manifests).
- Worker scripts MUST exit cleanly with no background processes.

---

## 2. Top-Level Component Map

```
helm-testgrid-matrix/
├── engine/                                 # Core execution engine
│   ├── scripts/                            # Bash entry points (cluster, dispatch, run, aggregate, sweep)
│   │   └── lib/                            # Shared shell helpers (assert resolution, packs, intents, lifecycle)
│   ├── asserts/                            # 36 registered assertion types (L1 20, L2 3, L3 12, dynamic 1) + registry.yaml
│   ├── templates/                          # 6 JSON schemas (scenario, pack, matrix, values-map, project, result),
│   │                                       #   scenario template, agent brief, ci/ templates
│   ├── packs/                              # Scenario packs
│   │   ├── capabilities/
│   │   └── configurations/
│   ├── defaults/                           # Engine default versions (versions.yaml)
│   ├── profiles/                           # Cluster profiles (addons.yaml, presets.yaml)
│   ├── policies/                           # Policy fixtures
│   │   ├── gatekeeper/
│   │   └── kyverno/
│   ├── testgrid/                           # Python project with two packages
│   │   ├── pyproject.toml                  # Console scripts: testgrid, helm-testgrid-matrix
│   │   └── src/
│   │       ├── testgrid/                   # Dashboard: cli.py, collect.py, render.py, catalog.py, recommendations.py,
│   │       │                               #   versions.py, intent_surfaces.py, templates/
│   │       └── helm_testgrid_matrix/       # Typer CLI: main.py, flags.py, commands/
│   └── skills/
│       ├── helm-swarm-test/
│       └── helm-testgrid-matrix/
│           ├── SKILL.md                    # 13-phase orchestrator skill
│           ├── scripts/                    # introspect-chart, locate-chart, scaffold-chart-test, scan-chart, sync-engine
│           ├── engine/                     # Generated copy of engine/, made by scripts/sync-engine.sh
│           └── references/
│               ├── workflow.md
│               ├── scenario-schema.md
│               ├── batch-workflow.md
│               ├── feasibility-discipline.md
│               ├── signals.yaml
│               └── integrations/           # Primers in 11 category subdirs
│                   ├── certificates/
│                   ├── cloud-native/
│                   ├── cni/
│                   ├── gateway-api/
│                   ├── ingress-controllers/
│                   ├── networking/
│                   ├── observability/
│                   ├── policy/
│                   ├── security/
│                   ├── service-mesh/
│                   └── storage/
├── examples/
│   └── sample-product-chart/
│       ├── helm-testgrid-matrix.yaml       # Project config
│       ├── chart/                          # The Helm chart under test
│       ├── integration-charts/             # Integration charts
│       └── chart-test/
│           ├── fixtures/                   # Shared TLS material, values files, manifests
│           ├── assertions/                 # Scripts that scenarios call with smoke-script
│           ├── asserts/                    # Consumer assert scripts + registry.yaml
│           ├── values-map.yaml             # Intent to chart values path
│           ├── versions.yaml               # Version overrides
│           ├── reports/                    # Generated evidence (consumer reports root)
│           └── scenarios/*.yaml            # Scenario definitions per integration variant (per `scenarios_dir: chart-test/scenarios` in `helm-testgrid-matrix.yaml`)
├── reports/                                # Reports root of the engine checkout (a consumer project uses chart-test/reports/)
│   ├── dist/                               # Dashboard rendered by testgrid
│   └── <run-id>/                           # Run directory (default run-<timestamp>)
│       ├── run-meta.yaml
│       ├── scenarios-snapshot.yaml
│       ├── result.yaml                     # Run-level summary
│       └── scenario-<id>-<ts>/
│           ├── result.yaml                 # Scenario outcome
│           └── artifacts/
│               ├── scenario.yaml
│               ├── applied-overrides.yaml
│               ├── chart/
│               ├── fixtures/
│               ├── manifests/
│               ├── render-drift.yaml
│               ├── logs/
│               └── versions.json
└── docs/                                   # Spec, project config, authoring, CI integration, plans
```

---

## 3. Component Responsibilities and Boundaries

### 3.1 Engine Scripts (`engine/scripts/*.sh`)
**Responsibility:** Drive cluster lifecycle, apply scenarios, run assertions, capture results.

**Key scripts and contracts:**

| Script              | Contract                                                                                     |
| ------------------- | -------------------------------------------------------------------------------------------- |
| `cluster-up.sh`     | Accept `PROVIDER=kind|minikube|k3d`, `CLUSTER_NAME=helm-testgrid-matrix-<id>`, spin up cluster.  |
| `cluster-down.sh`   | Accept the same `PROVIDER` + `CLUSTER_NAME`, tear down idempotently.                         |
| `apply-scenario.sh` | Read scenario YAML, apply `cluster.preinstall[]` (helm + raw_manifest), install product chart.|
| `run-scenario.sh`   | One scenario: up → apply → assert, write `scenario-<id>-<ts>/result.yaml` + `artifacts/`. Resolves each assert script (consumer `chart-test/asserts/<type>.sh` first, engine `asserts/` second) and runs it. Keeps the cluster on success unless `KEEP_CLUSTER=0`; tears it down on failure unless `KEEP_ON_FAILURE=1`. |
| `dispatch-swarm.sh` | Resolve a suite into scenarios and round-robin them across `num-agents` (default 2) agent briefs; write `run-meta.yaml` + `scenarios-snapshot.yaml`. `--run` executes the scenarios sequentially, one fresh kind cluster each (one cluster with `--profile`). `--dry-run [--porcelain]` previews the match. |
| `build-dashboard.sh`| Run `uv run testgrid build --reports <root> --out <root>/dist [--run id] [--scenarios dir]`. Skip with a warning and exit 0 when `uv` is missing. |
| `aggregate.sh`      | Compare the snapshot with the results; write `scenario-matrix.csv` + `lessons-learned.md`; request a dashboard refresh (best effort); exit by the strict contract. |
| `sweep-scenarios.sh`| Validate scenarios, project config, values map, assertion depths and pack order offline. |
| `profile-up.sh`     | Create one fresh kind cluster for `dispatch-swarm.sh --profile`. |
| `verify.sh`         | Preflight: check every command and file the engine needs; exit 1 with a punch list. |
| `check-custom-assertions.sh` | Lint consumer assert scripts (executable bit, `# DEPTH:` header, registry entry, matching depth). `verify.sh` runs it. |
| `orphan-audit.sh`   | Confirm that no `helm-testgrid-matrix-*` kind or minikube cluster and no such Docker container remains. |
| `scan-policies.sh`  | Run the pre-cluster policy gate that `helm-testgrid-matrix scan-policies` runs. |
| `benchmark-scenarios.sh` | Run completed scenarios sequentially on fresh kind clusters; append time, peak memory, status and artifacts path to `reports/benchmarks/results.csv`. |

Shared helpers sit in `engine/scripts/lib/`: `output-contract.sh` (assert resolution and result parsing), `scenario-packs.sh`, `product-intents.sh` and `product-lifecycle.sh`, among others.

**Invariants:**
- Every script accepts `--help` and exits non-zero on unknown flags.
- All scripts must `set -euo pipefail` and trap cleanup.
- `CLUSTER_NAME` is supplied via env var to engine scripts; scripts MUST reject any value that does not match the regex `^helm-testgrid-matrix-[a-z0-9-]+$` before any destructive op. This prefix invariant is **script-enforced**, not schema-enforced — the scenario YAML schema does NOT carry a cluster-name field.

### 3.2 Schema (`engine/templates/scenario.schema.json`)
**Responsibility:** Single source of truth for valid scenario shape.

**Key fields (current schema):**
- `id`: string matching `^[a-z0-9][a-z0-9-]*$` (required).
- `cluster.provider`: enum `kind | minikube | k3d | eks | gke | aks | vcluster` (required inside `cluster`).
- `cluster.k8s_version`, `cluster.config`: optional provider settings.
- `cluster.preinstall[]`: optional array of preinstall items. Each item has a `kind`: `helm` (default) or `raw_manifest`. A `raw_manifest` item has `kind` + `path` and an optional `namespace`.
- `product.chart` + `product.release` + `product.namespace`: required chart location, release name, and namespace.
- `product.set` / `product.values`: inline overrides (preferred shape on the 5 pre-mission scenarios) and/or path-to-values-file overrides. `values` takes one path or a list of paths. `product` also has `intents`, `namespace_labels` and `subcharts`.
- `capabilities[]` / `configurations[]`: ordered pack references `{ref: <category>/<name>}` (§3.10). `lifecycle`: upgrade, idempotency and rollback steps (§3.15).
- `asserts[]`: required key. A scenario with no pack references must also set `cluster` and at least one assert (`minItems 1`). `type` is a registry type (§3.3) or a consumer custom type; the schema defers custom types to depth enforcement and the consumer script.

**Cluster naming:** Cluster names do NOT live in the scenario YAML. They are supplied via the `CLUSTER_NAME` environment variable to engine scripts. The `^helm-testgrid-matrix-[a-z0-9-]+$` prefix rule is enforced by the engine scripts themselves (script-level guard), NOT by the JSON schema.

**Validation:** Every scenario YAML must pass `jsonschema` validation in CI and at runtime.

### 3.3 Assertion Runners (`engine/asserts/*.sh`)
**Responsibility:** Pluggable assertion types.

**Types:** `engine/asserts/registry.yaml` is the source of truth. It declares 36 types, each with a depth ceiling: L1 20, L2 3, L3 12 and `smoke-script` (depth `dynamic`). The "Assertions" section of `README.md` lists them by depth. Type names use hyphens (`pods-ready`, `helm-status-deployed`). `smoke-script` stays the escape hatch: it runs an arbitrary user script.

**Resolution:** `run-scenario.sh` runs `chart-test/asserts/<type>.sh` from the consumer project when it is executable, else the engine script in `engine/asserts/` (`resolve_assert_script` in `engine/scripts/lib/output-contract.sh`). A consumer `chart-test/asserts/registry.yaml` layers over the engine registry.

**Output contract:** A script prints `ASSERTION_RESULT: PASS|FAIL|SKIP`. It can also print one single-line JSON `ASSERTION_DETAIL:` and an `ASSERTION_DEPTH:` line. The runner takes the LAST `ASSERTION_RESULT:` line; without one it uses the exit code (0 = PASS, non-zero = FAIL).

**Invariants:** A SKIP does not fail a scenario. A FAIL dominates a mix of PASS, SKIP and FAIL.

### 3.4 Testgrid Python (`engine/testgrid/`)
**Responsibility:** Collect run directories from the reports root, render the HTML dashboard with matrix view, and host the `helm-testgrid-matrix` CLI.

**Packages** (one `pyproject.toml`, two console scripts: `testgrid` and `helm-testgrid-matrix`):
- `src/testgrid/` — the dashboard:
  - `cli.py` — entry point: `testgrid build --reports <root> --out <root>/dist` and `testgrid catalog`.
  - `collect.py` — discovers a run by `run-meta.yaml` with a `run_id` (any directory name; `run-test-*` is excluded), parses result YAMLs, aggregates into an in-memory matrix.
  - `render.py` — jinja2 templates → HTML + assets.
  - `templates/` — `home`, `runs`, `run`, `index`, `recommendations`, `support_matrix`, `versions` and `getting-started` (`*.html.j2`), a `_nav` partial and `style.css`.
  - Also `catalog.py`, `versions.py`, `recommendations.py` and `intent_surfaces.py` (§3.14).
- `src/helm_testgrid_matrix/` — the Typer CLI: `main.py`, `flags.py`, `commands/` (§3.8).

**Invariants:**
- `MECHANISM_CATEGORIES` is `addon, subchart, mesh, ingress, customer, cloud, version` (`render.py`).
- Custom statuses render gracefully (unknown status → grey "unknown" cell).
- Each scenario card MUST include anchor links to its artifact files.

### 3.5 Integration Primers (`engine/skills/helm-testgrid-matrix/references/integrations/<category>/`)
**Responsibility:** Hand-authored markdown primers documenting each integration variant.

**Structure:**
- One subdir per category.
- Within each category subdir, one `.md` primer per integration (`cert-manager.md`, `nginx-ingress.md`, etc.).
- Each primer documents: what it does, when to use it, required preinstall steps, sample value overrides, gotchas.

**Invariant:** Primer paths are discoverable by walking subdirs — no central registry needed.

### 3.6 Sample Product Chart + Scenarios (`examples/sample-product-chart/`)
**Responsibility:** Reference implementation showing how a consumer wires up their chart with helm-testgrid-matrix.

**Layout:**
- `chart/` — the Helm chart itself.
- `chart-test/fixtures/<category>/` — shared TLS, manifests, JWT keys per integration category.
- `chart-test/assertions/` — assertion scripts (`*.sh`) that scenarios call with `smoke-script`.
- `chart-test/scenarios/<category>-<integration>-<variant>.yaml` — individual scenario files (this path is fixed by the project's `helm-testgrid-matrix.yaml` `scenarios_dir: chart-test/scenarios` setting).
- `chart-test/asserts/` — optional consumer assert scripts (`<type>.sh`) and `registry.yaml` (§3.3, §3.13).
- `chart-test/packs/`, `matrix.yaml`, `values-map.yaml`, `versions.yaml`, `reports/` — optional packs (§3.10), matrix (§3.12), values map (§3.11), version overrides, generated evidence.
- `helm-testgrid-matrix.yaml` — project config, version 2: `chart_dir`, `scenarios_dir`, `scenario_sources`, `values_map` and `suites.<name>.tag_filter`. Paths are relative to the project root.
- A suite selects each scenario whose `tags` hold ANY tag of the suite's `tag_filter`. The suite name is not a tag.

### 3.7 Reports (`<reports>/<run-id>/`)
**Responsibility:** Immutable record of one run. The reports root is `chart-test/reports/` in a consumer project and `reports/` in the engine checkout when there is no project.

**Run directory** (`<reports>/<run-id>/`, written by `dispatch-swarm.sh`; the default run id is `run-<timestamp>`):
- `run-meta.yaml` — run metadata.
- `scenarios-snapshot.yaml` — frozen scenario metadata, including `product` and `asserts`.
- `result.yaml` — run-level summary of all scenario outcomes (written with `--run`).
- `scenario-<id>-<ts>/` — one directory per scenario.

**Required files per scenario directory:**
- `result.yaml` — outcome of one scenario: status, duration, failure details.
- `artifacts/scenario.yaml` — copy of scenario as run.
- `artifacts/applied-overrides.yaml` — final helm values dict (after merges).
- `artifacts/chart/` — vendored copy of the chart.
- `artifacts/fixtures/` — copied fixture files used.
- `artifacts/manifests/` — output of `kubectl get -o yaml` for resources created.
- `artifacts/render-drift.yaml` — changed field paths after product installation.
- `artifacts/logs/` — captured logs.
- `artifacts/versions.json` — `{helm, kubectl, kind, minikube, k8s_server, preinstalls}`; `gateway_api_crds` is added when present.

`run-scenario.sh` called alone writes `scenario-<id>-<ts>/` directly under the reports root. `dispatch-swarm.sh` sets `REPORTS_DIR` to the run directory. The dashboard goes to `<reports>/dist`.

**Invariant:** A reviewer can re-apply the scenario from artifacts alone without the source tree.

### 3.8 CLI Tool (`helm-testgrid-matrix` console script)
**Responsibility:** Single user-facing entry point that wraps engine scripts + testgrid.

**Subcommands:**
- `run` — plan a run: wraps `dispatch-swarm.sh` and writes one agent brief per matched scenario. It does not execute scenarios.
- `test` — full loop: verify, discover scenarios, run each through `run-scenario.sh`, fix failures with the LLM generator (unless `--no-fix`), rebuild the dashboard.
- `dashboard` — wraps `build-dashboard.sh`.
- `list integrations | variants` — list integrations and scenario variants.
- `generate matrix | pick | author | explore` — scenario generators (§3.9, §3.12).
- `new` — scaffold a new integration or capability test.
- `init` — create the `chart-test/` skeleton in a chart project.
- `fix` — apply an LLM-suggested fix to a chart and re-run the scenario.
- `scan-policies` — check a local Helm render with Kyverno and Gator.
- `check` — BYO chart check: chart + values + `success.yaml` → pass/fail.
- `doctor` — check that the required tools are installed; needs no project and creates no cluster.

**Implementation:** Python (typer-based), packaged as additional console script in `engine/testgrid/pyproject.toml`.

### 3.9 LLM Generator (`helm-testgrid-matrix generate ...`)
**Responsibility:** Author and discover novel scenario variants.

**Modes:**
- `pick` — interactive menu over (category, integration, variant) tuples; outputs scenario YAML.
- `author <description>` — LLM emits a scenario matching schema for the given description.
- `explore <chart> --integrations <list>` — LLM iteratively probes combinations, runs them via CLI `run`, reads results, proposes next combo until budget exhausted.

**LLM interface:** Subprocess shell-out to the host droid/agent CLI (configurable via `CTS_LLM_CMD` env var; default discovers `droid` binary). No direct API keys handled by helm-testgrid-matrix.

### 3.10 Scenario Packs (`engine/packs/`)
**Responsibility:** Supply the inputs for one capability or one configuration: preinstall items, intents and assertions.

**Structure:**
- Engine packs: `engine/packs/<axis>/<category>/<name>/pack.yaml`. The axes are `capabilities` and `configurations`. Shipped packs: `engine/packs/capabilities/certificates/cert-manager` and `engine/packs/configurations/rbac/create`.
- Consumer packs: `chart-test/packs/<axis>/<ref>/pack.yaml`.
- A scenario lists packs under `capabilities:` and `configurations:` as `{ref: <category>/<name>}` items.
- `engine/templates/pack.schema.json` requires `preinstall`, `intents`, `asserts` and `min_depth`.

**Invariants:**
- A consumer pack wins over the engine pack with the same reference. The loader never mixes files from the two.
- Preinstall order: `cluster.preinstall` first, then the packs in the order the scenario lists them. After `$product` resolves, each Helm release name is unique in its namespace, including the product release.
- Pack assertions run before the scenario's own assertions. Each pack result carries `asserts[].pack`.
- An unresolved pack reference stops the run before cluster setup.

**Code:** the loader is `engine/testgrid/src/helm_testgrid_matrix/commands/pack_spec.py`. The shell entry is `scenario_pack_plan` in `engine/scripts/lib/scenario-packs.sh`.

### 3.11 Values Map (`chart-test/values-map.yaml`)
**Responsibility:** Map each pack intent (for example `rbac.create`) to a path in the chart's values.

**Rules:**
- `init` drafts the map once, only when the file is missing (`commands/values_map.py`). The project config key is `values_map`.
- The runner needs the map only for a scenario that uses intents.
- Value order, later wins: chart defaults, `product.values` files, mapped intents, `product.set`.
- An unknown intent stops the run before any cluster work. A declared `unsupported` intent records a `SKIP` with its reason; the result lists each gap under `unsupported_intents`.

### 3.12 Matrix Generation (`helm-testgrid-matrix generate matrix`)
**Responsibility:** Expand `chart-test/matrix.yaml` into scenario files. The command uses no LLM and runs no scenario.

**Rules:**
- Input: optional `chart-test/matrix.yaml` (`engine/templates/matrix.schema.json`) with `axes` (`k8s_version`, `capabilities`, `configurations`), `strategy` and `exclude`.
- Strategies: `full` and `curated`. `pairwise` is the schema default, but the command exits 2 for it, and when `strategy` is absent.
- Output: `chart-test/scenarios/generated/`. Each file has one `cluster.k8s_version`, two pack references, the tag `matrix` and a `generated_by` record. The same inputs give identical files.

**Code:** `commands/generate_matrix_cmd.py`, `commands/matrix_spec.py`.

### 3.13 Assertion Depth Ladder
`engine/asserts/registry.yaml` cites this ladder as "architecture §3.A".

- L0 inspects a Helm render (no cluster). L1 checks live object presence. L2 checks operational state (readiness, connectivity). L3 checks behavior (traffic, enforcement). Depth and status are independent: a failed L3 check still records L3.
- The registry declares the ceiling of each type. A check can report less than its ceiling: a render-only L1 check records L0. `smoke-script` is `dynamic`: its probe reports `ASSERTION_DEPTH`.
- Each engine assert script has a `# DEPTH:` header that must match the registry. `sweep-scenarios.sh` enforces this and rejects a type that the merged registry lacks.
- A consumer `chart-test/asserts/registry.yaml` layers over the engine registry; consumer entries win.
- A pack's `min_depth` (`L2` or `L3`) is checked against the merged registry: at least one required assertion of the pack must reach it. A `dynamic` check cannot satisfy it.

### 3.14 Failure Causes, Chart Context and Intent Surfaces (`engine/testgrid/src/testgrid/`)
**Failure causes:** `Scenario.failure_causes` (`collect.py`) gives one `FailureCause(stage, assert_type, depth_level, detail_json)` for each failing assert. A failing scenario with no failing assert gets one cause from `fail_stage` (`unknown` when it is empty).

**Classification:** `recommendations.py` classifies a failure from its stage, assert type, depth and the machine fields of the JSON detail. A text match is the fallback.

**Chart context:** A fix prompt can include a chart-context block: the chart README, hits from the values schema, values-map entries and the assertion DETAIL json. Each part is fenced as untrusted data and has a size cap.

**Intent surfaces:** `INTENT_SURFACES` (`intent_surfaces.py`) maps 9 intents (`ingress.enable`, `ingress.className`, `networkPolicy.enable`, `rbac.create`, `pdb.enable`, `securityContext.pod`, `securityContext.container`, `scheduling.nodeSelector`, `probes.readiness`) to resource kinds, values-key suffixes and a value type. The values-map drafter (`commands/values_map.py`) and the chart-gap recommendations (`recommendations.py`) both read it. An unsupported intent gives one `chart-gap` recommendation for each scenario and intent; it names the resource kinds and values keys.

### 3.15 Product Lifecycle (`lifecycle` in a scenario)
**Responsibility:** Check an upgrade, a reapply and a rollback of the product release.

**Rules:**
- A scenario can set `lifecycle` with `upgrade_from {chart, version}`, `idempotency` and `rollback`. `rollback` requires `upgrade_from`.
- `upgrade_from` installs the old chart as revision 1, then upgrades the release to `product.chart`.
- `idempotency` reapplies the product. The Helm manifest must stay unchanged, and the checks repeat.
- `rollback` restores revision 1 after the checks pass, and the checks repeat.
- Render drift is diagnostic. A failed install or upgrade stops the scenario.

**Code:** `load_product_lifecycle` in `engine/scripts/lib/product-lifecycle.sh`.

---

## 4. Data Flow

### 4.1 Local Run Flow (kind/minikube)
```
user                 cli              run-scenario.sh     cluster              testgrid
 │                    │                  │                  │                    │
 │─test (suite)─────▶│                  │                  │                    │
 │                    │─run a scenario──▶│                  │                    │
 │                    │                  │─cluster-up──────▶│ (kind boot)        │
 │                    │                  │─preinstall+chart▶│ (helm + raw_mfst) │
 │                    │                  │─asserts─────────▶│                    │
 │                    │                  │◀──results───────│                    │
 │                    │                  │─cluster-down───▶│ (KEEP_CLUSTER=0)   │
 │                    │                  │─write result+artifacts──────────────▶│
 │                    │─build-dashboard─────────────────────────────────────────▶│
 │◀──dashboard────────│                                                          │ (renders HTML)
 │ (dispatch-swarm.sh --run runs the same run-scenario.sh loop from the shell, one fresh cluster per scenario)
 │ (helm-testgrid-matrix run only plans: it writes one agent brief per scenario)
```

### 4.2 Cloud-Native Flow (Milestone 8 — authored only)
```
user                 cli              engine.sh
 │                    │                  │
 │─list cloud-native─▶│                  │
 │◀──gke/eks/aks──────│                  │
 │                    │                  │
 │─generate author────▶│ (LLM writes)    │
 │◀──scenario.yaml────│                  │
 │                    │                  │
 │ (user ships YAML to their own GKE cluster — out of repo scope)
```

### 4.3 Explore Flow (Milestone 10)
```
user                 cli              engine.sh            LLM (droid CLI)
 │                    │                  │                     │
 │─generate explore──▶│                  │                     │
 │                    │─propose combo───────────────────────▶│
 │                    │◀──scenario YAML─────────────────────│
 │                    │─CTS_RUN_CMD─────▶│                     │
 │                    │◀──result.yaml───│                     │
 │                    │─feed result─────────────────────────▶│
 │                    │◀──next combo or DONE────────────────│
 │ (loop until budget exhausted)
 │◀──summary report──│                  │                     │
```

---

## 5. Key Invariants

These invariants hold across the entire system. Worker violations of these are mission-blocking:

1. **Cluster prefix:** Any cluster operation MUST verify the cluster name starts with `helm-testgrid-matrix-` before proceeding.
2. **Schema validity:** Every scenario file MUST validate against `engine/templates/scenario.schema.json` before being run.
3. **Artifact completeness:** Every successful run MUST produce `artifacts/scenario.yaml`, `artifacts/applied-overrides.yaml`, `artifacts/versions.json` at minimum.
4. **Dashboard determinism:** Re-rendering the dashboard against the same `reports/` directory MUST produce byte-identical output (except for absolute timestamps embedded in render).
5. **No orphan processes:** After any script exits (success or fail), `docker ps` MUST NOT show stranded helm-testgrid-matrix-* containers and `kind get clusters` / `minikube profile list` MUST NOT contain helm-testgrid-matrix-* entries.
6. **Cloud-native discipline:** No `kubectl --context` pointing at a non-local cluster from any script in this repo.
7. **Versions captured:** Every run records exact tool versions in `artifacts/versions.json` for reproducibility.
8. **Pack resolution:** Pack resolution never mixes consumer and engine files. A consumer pack wins as a whole.
9. **Intent resolution:** Intent resolution happens before cluster work. An unknown intent stops the run; an unsupported intent records SKIP.
10. **SKIP and FAIL:** A SKIP never fails a scenario. A FAIL dominates.

---

## 6. Component Interaction Boundaries

| From             | To                  | Mechanism                              |
| ---------------- | ------------------- | -------------------------------------- |
| CLI              | engine scripts      | Subprocess + env vars                  |
| CLI              | testgrid python    | `dashboard` shells out to `build-dashboard.sh` (`uv run testgrid build`); `new`, `scan-policies`, `test` and `values_map` import `testgrid.*` in-process |
| Engine scripts   | kind/minikube       | `kind ...` / `minikube ...` CLI        |
| Engine scripts   | k8s cluster         | `kubectl` + `helm`                     |
| Engine scripts   | reports/            | Direct file writes                     |
| Engine scripts   | testgrid python     | `build-dashboard.sh` → `uv run testgrid build` (`aggregate.sh` calls it best effort) |
| Runner           | packs + values map  | Read-only files: packs from the project first, engine second; the values map from the project |
| Testgrid python  | reports/            | Read-only filesystem walk              |
| Testgrid python  | dashboard HTML      | jinja2 render → file write             |
| LLM generator    | host droid CLI      | Subprocess shell-out                   |
| LLM generator    | CLI run subcommand  | Subprocess `CTS_RUN_CMD` (default `helm-testgrid-matrix run`) |

---

## 7. Milestone-to-Component Mapping

| Milestone               | Primary components touched                                       |
| ----------------------- | ---------------------------------------------------------------- |
| 1 engine-foundations    | engine/scripts, engine/templates, engine/skills/.../integrations (reorg), reports artifact contract, test harness |
| 2 dashboard-uplift      | engine/testgrid, dashboard templates                             |
| 3 certificates          | integrations/certificates/, examples/sample-product-chart/chart-test/fixtures/certificates/, scenarios |
| 4 ingress-controllers   | integrations/ingress-controllers/, scenarios                     |
| 5 gateway-api-variants  | integrations/gateway-api/, scenarios                             |
| 6 service-mesh          | integrations/service-mesh/, scenarios                            |
| 7 policy-engines        | integrations/policy/, scenarios                                  |
| 8 cloud-native-primers  | integrations/cloud-native/, AUTHORED-ONLY scenarios              |
| 9 cli-tool              | engine/testgrid (new CLI module + console script entry)          |
| 10 llm-generator        | engine/testgrid generate subcommand, host droid CLI integration  |

---

## 8. Risk Hot-Spots (Where Workers Need Extra Care)

These are coupling points from the earlier engine-investigation subagent report. Workers in affected milestones must read this section. Items marked Resolved were re-checked against the source tree on 2026-12-23. Items 8, 9 and 11 were not re-checked.

1. **Hardcoded kind backends** — Resolved. `cluster-up.sh` and `cluster-down.sh` accept `kind|minikube|k3d` (`cluster-up.sh:21,136`; `cluster-down.sh:17`).
2. **Helm-only apply** — Resolved. A preinstall item has `kind` `helm` or `raw_manifest` (`scenario.schema.json:185-237`).
3. **Schema `additionalProperties: false`** — Resolved. A `oneOf` of per-kind subschemas covers helm and `raw_manifest` items (`scenario.schema.json:185-237`).
4. **Dispatch swarm snapshot** — Resolved. `scenarios-snapshot.yaml` carries `product` and `asserts` (`dispatch-swarm.sh:446-464`).
5. **Testgrid enumerates `run-*` dirs only** — Resolved. `collect.py` discovers a run by `run-meta.yaml` with a `run_id`, not by name (`collect.py:613-640`). The exit code of `build-dashboard.sh` for single-scenario outputs was not re-checked.
6. **Envoy-gateway primer** — Resolved. It uses `oci://docker.io/envoyproxy/gateway-helm` (`references/integrations/gateway-api/envoy-gateway.md:10,111`).
7. **mypy missing stubs** — Resolved. `mypy` and `types-PyYAML` are dev dependencies (`engine/testgrid/pyproject.toml:17-23`). CI runs the `mypy (testgrid)` job (`.github/workflows/engine-ci.yml:102-115`).
8. **Yamllint/shellcheck style errors** — 57 + 7 existing errors on tracked files. Workers must fix these in milestones touching those files (clean as you go).
9. **Reports schema drift** — Run-1 (minimal) vs Run-2 (rich) snapshots have different shapes. F1.4 + F2.4 must accept both for backward compatibility; new runs use the rich shape.
10. **Examples/fixtures/assertions empty** — Resolved. `examples/sample-product-chart/chart-test/fixtures/` and `chart-test/assertions/` hold files (82 entries in `assertions/`).
11. **5 scenarios use inline `product.set`** — workers extending these must preserve inline style unless the new fixture system supersedes it.

---

## 9. Open Architectural Decisions (To Be Pinned During Implementation)

The following decisions are deferred to the workers in the relevant milestones but must be documented in the related primer / commit message when made:

- **D1** (F1.2): Schema shape for `raw_manifest` preinstall — flat `kind+path` or nested under `manifest:` key. Recommendation: flat for consistency with helm. **Resolved:** flat `kind` + `path` (`scenario.schema.json:230-232`).
- **D2** (F2.1): Artifact link target — anchor to file:// URL vs embedded base64. Recommendation: file:// (smaller HTML, easier to grep).
- **D3** (F9.1): CLI library choice — `typer` vs `click`. Recommendation: `typer` (already in modern Python ecosystem; integrates with pydantic). **Resolved:** `typer` (`engine/testgrid/pyproject.toml:10`).
- **D4** (F10.2): LLM provider abstraction — `subprocess + droid` vs `subprocess + agent` vs both. Recommendation: env-var `CTS_LLM_CMD` resolves to user's preferred CLI; default discovers `droid`. **Resolved:** `CTS_LLM_CMD`, else `droid` on PATH (`generate_author_cmd.py:65-72`, `generate_explore_cmd.py:83-98`).

Workers MUST NOT introduce new architectural decisions of similar scope without orchestrator approval.
