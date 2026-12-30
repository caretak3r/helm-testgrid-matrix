---
name: helm-testgrid-matrix
description: |
  Scan a Helm chart, select matching integration primers, and test the chart
  on isolated local clusters. Use for "test this chart", "test this chart
  with <X>", or "/helm-testgrid-matrix <verb>". With no named integration,
  `test` scans and runs the matching local integrations without per-item
  prompts. `scan` only shows the plan; `new <integration>` generates and
  runs one scenario. Bundles its own runner; read the workflow for
  mode-specific prerequisites. Docker, kind, and kubectl are for live runs.
allowed-tools: [Read, Write, Edit, Bash, Grep, Glob]
---

# helm-testgrid-matrix

Generative integration-test harness for Helm charts. User prompts in
natural language ("test this chart with cert-manager"); the skill
introspects the chart, checks feasibility, generates override values +
helm tests + scenario YAML, then (by default) runs it on a real kind
cluster and refreshes the dashboard.

The full procedure lives in **`references/workflow.md`** — read it before
executing. This file is just the dispatcher.

## When to invoke

- "test this chart with X", "new scenario for X", "see if this chart works
  with X", "what if customer has X"
- `/helm-testgrid-matrix <test|scan|new|run|swarm|dashboard|init|status> [chart-directory] [args]`
- User is in a directory tree with (or that should have) a `Chart.yaml`

## When NOT to invoke

- User wants to hand-write a scenario → point at `references/scenario-schema.md`
- Non-Helm test framework
- The chart in question IS an OSS addon (this skill tests *consumers* of
  addons, not the addons themselves)

## Verbs

| Verb | Action |
|------|--------|
| `scan` | List the integrations this chart should be tested against (`scripts/scan-chart.sh`). Writes nothing, touches no cluster. |
| `test [chart-directory]` | Scan, generate, and run each matching local integration without per-item prompts. Read `references/batch-workflow.md`. |
| `new <integration>` | Generate artifacts → (default) run end-to-end. `diff-only`/`--dry-run` stops after writing. |
| `run <scenario-id>` | Execute an existing scenario through the engine |
| `swarm <suite>` | Dispatch a whole suite (`pr-subset`/`nightly-full`/`customer-replica`) |
| `dashboard` | Build + open the testgrid dashboard |
| `init` | Scaffold `chart-test/` and review a draft values map once per chart (Phase 5) |
| `status` | Scenarios known, last run, dashboard link |

## Supported integrations

The primer tree at `references/integrations/` is the source of truth.
`references/signals.yaml` selects candidates from this tree; selection is
not a compatibility verdict. If a requested primer is absent, report that
gap instead of inventing an integration recipe.

## Packs, values map and matrix

- Packs sit in `engine/packs/<axis>/<category>/<name>/pack.yaml` (axes
  `capabilities`, `configurations`). A consumer pack in
  `chart-test/packs/<axis>/<ref>/` wins; the loader never mixes the two. See
  `references/scenario-schema.md` and `engine/templates/pack.schema.json`.
- A pack sets `min_depth` to `L2` or `L3`, checked against the merged registry
  (`engine/asserts/registry.yaml` plus a consumer overlay).
- `chart-test/values-map.yaml` maps each pack intent to a values path; `init`
  writes a draft. An absent intent stops the run before any cluster work; an
  `unsupported` intent records SKIP. See `references/workflow.md`.
- `init` ends with one feasibility line per pack, engine packs and
  `chart-test/packs/` alike, read from the values map. The format is
  `POSSIBLE <axis>/<ref>` or `IMPOSSIBLE <axis>/<ref> - <intent>: <reason>`
  (more than one reason joins with `; `). A pack is `IMPOSSIBLE` when an intent
  it requests is `unsupported` or absent from the map. A pack that requests no
  intent is `POSSIBLE`. The report is read-only and also prints when `init`
  changes nothing. One `Source:` line above the pack lines names the map that
  the report reads: `draft values map (drafted this run, not reviewed)` when
  `init` wrote the map in this run; `draft values map (written by an earlier
  init run, not reviewed)` when the map still has the first-line comment
  `# DRAFT: written by htm init, not reviewed. ...` that `init` writes;
  `reviewed values map` otherwise. A person deletes that comment line after the
  review.
- `chart-test/matrix.yaml` (optional) expands with
  `helm-testgrid-matrix generate matrix` (`full`, `curated`; `pairwise` is
  rejected). Schema: `engine/templates/matrix.schema.json`.

## Phase overview

For one integration, follow `references/workflow.md` and halt that item on
FAIL / IMPOSSIBLE. For `test`, follow `references/batch-workflow.md`; a
failed item does not abort the remaining integrations.

| # | Phase | Output |
|---|-------|--------|
| 1 | Parse intent | action + integration + mode |
| 2 | Locate chart (`scripts/locate-chart.sh`) | chart_dir, project_dir |
| 3 | Scaffold `chart-test/` (`scripts/scaffold-chart-test.sh`) | dirs + config |
| 4 | Load primer (`references/integrations/<category>/<x>.md`) | checklist + patterns |
| 5 | Introspect (`scripts/introspect-chart.sh`) | chart profile JSON |
| 6 | **Feasibility verdict** | POSSIBLE / POSSIBLE-WITH-CAVEATS / IMPOSSIBLE |
| 7 | Generate values override | `chart-test/fixtures/<id>-values.yaml` |
| 8 | Generate helm tests (gated) | `chart/templates/tests/<id>-test.yaml` |
| 8.5 | Generate smoke-script | `chart-test/assertions/<id>-helm-test.sh` |
| 9 | Generate scenario | `chart-test/scenarios/<id>.yaml` |
| 10 | **Review planned diff** | confirm interactively; `--yes` / `CTS_NON_INTERACTIVE=1` uses the requested mode |
| 10.5 | Preflight (docker/kind/kubectl/helm/yq/jq) | go / no-go |
| 11 | Spin up kind + run (`engine/scripts/run-scenario.sh`) | result.yaml |
| 12 | Dashboard (`engine/scripts/build-dashboard.sh`) | dist/index.html |
| 13 | Lessons-learned | `reports/.../lessons-learned.yaml` |

## Discipline

Read [Feasibility discipline](references/feasibility-discipline.md) before
you assess a chart or write a primer. Cite the chart profile for each
verdict. On **IMPOSSIBLE**, report the blocker. Do not generate artifacts
or use a cluster for that item.

## References

- `references/workflow.md` — full phase-by-phase procedure (read first)
- `references/scenario-schema.md` — scenario contract + provenance + pack references
- `references/batch-workflow.md` — headless scan → generate → run loop (`test`)
- `references/integrations/<category>/*.md` — per-integration primers (source of truth
  for supported integrations)
- `references/signals.yaml` — chart signal → primer map used by `scan`
- `scripts/` — locate-chart, scaffold-chart-test, introspect-chart, scan-chart, sync-engine
- `assets/` — scenario + helm-test + suite-config templates
- `engine/` — bundled runner (run-scenario, build-dashboard, asserts, testgrid)
- `engine/packs/` — bundled capability and configuration packs
- `engine/asserts/registry.yaml` — assertion types and depths
- `engine/templates/{pack,matrix,values-map}.schema.json` — pack, matrix and values-map schemas
