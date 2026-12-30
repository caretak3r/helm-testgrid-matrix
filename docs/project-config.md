# Project config: `helm-testgrid-matrix.yaml`

Every consumer project has one file named `helm-testgrid-matrix.yaml` at its
root. The engine uses it to find scenarios and to resolve suites.

## Project layout

```
my-chart-repo/
├── helm-testgrid-matrix.yaml     # project config (this file)
├── chart/                        # the chart (or Chart.yaml at the project root)
└── chart-test/
    ├── matrix.yaml               # optional matrix declaration
    ├── values-map.yaml           # draft paths for product.intents
    ├── scenarios/                # scenario YAML files
    ├── fixtures/                 # values files, manifests
    ├── assertions/               # custom smoke scripts
    └── reports/                  # run output (add to .gitignore)
```

Run `helm-testgrid-matrix init` in the project directory. The command creates
a version 2 config, a `minimal` scenario, a draft values map and the
`chart-test/` directories. It keeps existing config files, maps and
scenarios. For a chart in a different directory, run
`helm-testgrid-matrix init --chart deploy/helm`.

The command then prints one line for each pack, from the engine and from
`chart-test/packs/`. The line is `POSSIBLE <axis>/<ref>` or
`IMPOSSIBLE <axis>/<ref> - <intent>: <reason>`. A pack is `IMPOSSIBLE` when
the values map marks an intent that the pack requests as `unsupported`, or does
not list it. The reason is the one in the map. The report changes no file and
prints again when `init` changes nothing.

One `Source:` line above the pack lines names the map that the report reads.
`init` writes a draft with the first line `# DRAFT: written by htm init, not
reviewed. Delete this line after review.` The line is a YAML
comment. The line is not part of the map schema. The `Source:` line says
`draft values map (drafted this run, not reviewed)` when `init` wrote the map in
this run. It says `draft values map (written by an earlier init run, not
reviewed)` when the file still has that first line. It says `reviewed values
map` when the file has no such line: a hand-written map, or a draft from which
a person removed the line. A verdict from a draft can be wrong: review the
draft, then delete the line.

## Project discovery

The commands find the project directory in different ways.

- `new`, `list`, `generate pick`, `generate matrix`, `test`, `run`, and `fix` use
  `--project-dir`, then the `PROJECT_DIR` environment variable. Then they walk
  up from the current directory to the first one that holds
  `helm-testgrid-matrix.yaml`. If they find none, they exit with 2 and print
  `no helm-testgrid-matrix.yaml found in <cwd> or its parent directories`.
- `dashboard` uses the same search order. If it finds no project, it does not
  stop. It builds the dashboard from the reports directory of the engine
  checkout (see Reports directory).
- `init` uses `--project-dir`, or else the current directory. It uses
  `--chart` first, then `chart_dir`. If neither is set, it looks for
  `Chart.yaml` at `.` and `chart/`. If it finds none,
  it exits with 2 and prints `no Chart.yaml found at <path>. Pass --chart PATH.`
- Scenario scripts walk up from the scenario file. They stop at the first
  directory that holds `helm-testgrid-matrix.yaml`. `test` sets `PROJECT_DIR`
  for them.

## Keys

| Key | Type | Default | Missing key |
|-----|------|---------|-------------|
| `schema_version` | integer | `1` | Use `2` to enable the new fields. |
| `project.name` | string | `unknown` | The brief uses `unknown` as the project name. |
| `chart_dir` | directory | auto | Infer the chart location when creating scenarios. |
| `scenarios_dir` | string, project-relative | `chart-test/scenarios` | The default directory is used. |
| `scenario_sources` | list of directories | `[]` | Search only the primary directory. |
| `values_map` | file | `chart-test/values-map.yaml` | Use the default file for `product.intents`. |
| `registries` | list of hosts with optional ports | `[]` | No registries declared. |
| `pull_secrets` | list of existing Secret names | `[]` | No pull secrets declared. |
| `dependencies` | list of chart names | `[]` | No dependencies declared. |
| `suites.<name>.tag_filter` | list of strings | none | The suite does not exist. See below. |
| `suites.<name>.max_minutes` | integer | none | Not read by the engine. It is a note for humans. |

### Version 2 paths and declarations

Use paths relative to the project root. Keep all paths inside the project.
To upgrade a version 1 or unversioned config, set `schema_version: 2`.
The [project schema](../engine/templates/project.schema.json) lists the
accepted fields. The scenario and values map formats keep their own versions.

- `init` and `new` write scenarios to `scenarios_dir`. `generate matrix` writes
  to its `generated/` subdirectory. All three use `chart_dir` for `product.chart`.
- `run`, `test`, `list variants` and `generate pick` search the primary
  directory and each extra source recursively for `*.yaml` and `*.yml`.
  Each directory must exist. Overlapping directories include each file once.
  For another repository, check it out under the project and list its
  scenario directory. The engine does not fetch repositories.
- `fix` searches these directories for a scenario ID. An explicit chart
  path in a fix prompt takes precedence over `chart_dir`.
- The runner requires the configured map only for scenarios with intents.
  The sweep validates the project, the map if present, and the scenario files.
- Registry, pull secret and dependency lists describe prerequisites. They do
  not cause logins, create Secrets or download charts. Supply names only.
  Keep credentials out of the config.

### Review the values map

`init` creates the [v1 map](../engine/templates/values-map.schema.json) only
if it is missing. The draft matches declared values to direct `.Values`
references in templates of the expected kind. It includes resources that
are off by default. Check the paths before you use them. The scan cannot
resolve indirect lookups or prove how Helm renders a resource.

The draft covers Ingress, NetworkPolicy, RBAC, PodDisruptionBudget,
pod and container security contexts, node selectors and readiness probes.
Only a direct single positive gate qualifies as an enable switch: one
`if .Values.x.enabled` or `with` before `kind:`. Conditions with `and` or `or`,
`else` branches, nested gates and closed blocks stay unresolved. The v1
`product.intents` field accepts strings, numbers and booleans. For a
mapping such as `nodeSelector`, use the draft path in a values file
and supply that file through `product.values`.

If several paths match, `init` asks once in a terminal. Enter one or more
listed choices, separated by spaces. For example, enter
`ingress.enable=web.ingress.enabled ingress.className=web.ingress.className`.
Press Enter to leave all choices open. With `CTS_NON_INTERACTIVE=1` or
without a terminal, the command does not prompt.

Each unresolved intent stays in `unsupported` with a reason. A scenario
that requests it gets a `SKIP`. To confirm a path later, remove its
`unsupported` entry and add the mapping under `intents`. Keep the reviewed
map with the chart. To preview a new draft without replacing it, run
`engine/skills/helm-testgrid-matrix/scripts/introspect-chart.sh <chart_dir> --values-map`
from the engine repository with `uv` available.

### `suites.<name>.tag_filter`

A suite selects scenarios by tag. A scenario joins the suite when its `tags`
list holds at least one tag from `tag_filter`. The suite name is only a lookup
key. It is not a tag.

If the suite is not defined, or `tag_filter` is empty, the run stops with
`suite '<name>' not defined or has empty tag_filter`. `test` exits with 1.
Use `run --suite all` to prepare briefs without a tag filter. Dispatch
excludes authored-only and cloud scenarios from that selection by default.
For direct execution, omit `--suite` from `test` to select all scenarios.
See the [execution paths](spec.md#component-map).

### Missing config file

If automatic project discovery fails, `run` and `test` exit with 2.
An explicit project directory bypasses discovery. In that case, `run`
can find files in the default scenarios directory, but dispatch still
requires `helm-testgrid-matrix.yaml`. Without it, `test --suite` cannot
resolve a tag filter. Rename a legacy `chart-test-swarm.yaml` or run
`helm-testgrid-matrix init`.

## Example

```yaml
schema_version: 2
project: { name: my-product }
chart_dir: deploy/helm
scenarios_dir: chart-test/scenarios
scenario_sources: [vendor/partner/chart-test/scenarios]
values_map: chart-test/my-values-map.yaml
registries: [registry.example.com:5000]
pull_secrets: [private-images]
dependencies: [redis]
suites:
  pr-subset:        { tag_filter: [pr-subset],        max_minutes: 15 }
  nightly-full:     { tag_filter: [nightly] }
  customer-replica: { tag_filter: [customer-replica] }
```

## Matrix declaration

Use `chart-test/matrix.yaml` to declare the combinations to test. The
[matrix schema](../engine/templates/matrix.schema.json) defines the input.
This file alone does not create or run scenarios.

```yaml
axes:
  k8s_version: [v1.31.0, v1.32.0]
  capabilities: [certificates/cert-manager, service-mesh/istio]
  configurations: [security-context/restricted, network-policy/default-deny]
strategy: full
exclude:
  - capabilities: [service-mesh/istio]
    k8s_version: v1.31.0
```

Supply all three axes. Each list must contain at least one value and no
duplicates. Use each key only once per mapping. Use version strings such
as `v1.31.0` or `"1.31"`. Use
`category/name` strings for packs. Set `strategy` to `full`, `pairwise`
(the default), or `curated`.

Omit `exclude` to keep all combinations for the selected strategy. Each
rule selects one or more axes. For `k8s_version`, supply one string.
For `capabilities` or `configurations`, supply a list. Each value must
occur on its axis. A rule matches when all its selected axes match.
Any entry in a pack list can match. The example excludes Istio on
Kubernetes v1.31.0 for both configurations.

### Generate matrix scenarios

Run `helm-testgrid-matrix generate matrix` from the project. If you omit
`strategy`, the command uses `pairwise`.

- `full` combines every capability with every configuration for each version.
  The example produces six scenarios after exclusions.
- `curated` pairs the first capability with the first configuration, the
  second with the second, and so on. Supply equal list lengths. The command
  repeats these pairs for each version and applies the same exclusions.
  With this strategy the example produces three scenarios.
- `pairwise` is the default. It writes a small set of scenarios in which
  every pair of values from any two axes occurs at least once. The command
  chooses rows with a fixed greedy rule. It uses no random numbers. A pair
  that only excluded combinations can reach is not required. This strategy
  writes fewer scenarios than `full` when each axis has three or more values.
  The rows depend on the order of each axis and of its values in
  `matrix.yaml`. If you reorder a list, the command can select other
  combinations and write other files.

Each file in `chart-test/scenarios/generated/` has one `cluster.k8s_version`,
two pack references, the `matrix` tag and a `generated_by` record. The
command uses the project name for both release and namespace, or `sample`
if the name is absent. The runner rejects unresolved pack references before
cluster setup. Generation alone does not test the chart.

The same inputs produce identical files for every strategy. The stamp has no
date or time. Regeneration removes obsolete files only when their names and
contents match the generated checksum.
Keep manual edits in a separate scenario with its own ID and file name.
The command stops before publication if it finds a modified stamped file
or a hand-written file at a target path.

## Reports directory

The `--reports-dir` option sets the reports directory. Otherwise the
`REPORTS_DIR` environment variable sets it. Otherwise `test`, `run`, `fix`, and
`dashboard` use `chart-test/reports/` in the project. The project comes from
the discovery rule above. If the project has no `chart-test/` directory, they
use `reports/` in the engine checkout. `dashboard` also uses `reports/` in the
engine checkout when it finds no project.
