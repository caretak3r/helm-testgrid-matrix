# Project config: `helm-testgrid-matrix.yaml`

Every consumer project has one file named `helm-testgrid-matrix.yaml` at its
root. The engine uses it to find scenarios and to resolve suites.

## Project layout

```
my-chart-repo/
├── helm-testgrid-matrix.yaml     # project config (this file)
├── chart/                        # the chart (or Chart.yaml at the project root)
└── chart-test/
    ├── scenarios/                # scenario YAML files
    ├── fixtures/                 # values files, manifests
    ├── assertions/               # custom smoke scripts
    └── reports/                  # run output (add to .gitignore)
```

Run `helm-testgrid-matrix init` in the project directory. The command creates
the config, a `minimal` scenario, and the `chart-test/` directories. It never
overwrites an existing file.

Scenario scripts find the project root by walking up from the scenario file.
They stop at the first directory that contains `helm-testgrid-matrix.yaml`.

## Keys

| Key | Type | Default | Missing key |
|-----|------|---------|-------------|
| `schema_version` | integer | none | Not read by the engine. Set it to `1`. |
| `project.name` | string | `unknown` | The brief uses `unknown` as the project name. |
| `scenarios_dir` | string, project-relative | `chart-test/scenarios` | The default directory is used. |
| `suites.<name>.tag_filter` | list of strings | none | The suite does not exist. See below. |
| `suites.<name>.max_minutes` | integer | none | Not read by the engine. It is a note for humans. |

### `scenarios_dir`

The engine searches this directory recursively for `*.yaml` and `*.yml` files.
If the directory does not exist, `dispatch-swarm.sh` stops with an error.

### `suites.<name>.tag_filter`

A suite selects scenarios by tag. A scenario joins the suite when its `tags`
list holds at least one tag from `tag_filter`. The suite name is only a lookup
key. It is not a tag.

If the suite is not defined, or `tag_filter` is empty, the run stops with
`suite '<name>' not defined or has empty tag_filter`. The suite name `all`
needs no entry. It selects every scenario file.

### Missing config file

If the file is absent, `dispatch-swarm.sh` stops with
`no helm-testgrid-matrix.yaml at <path>`. If the project has the old name
`chart-test-swarm.yaml`, rename it. The `--integration` and `--all` options of
`run` use the default scenarios directory when the file is absent.

## Example

```yaml
schema_version: 1
project: { name: my-product }
scenarios_dir: chart-test/scenarios
suites:
  pr-subset:        { tag_filter: [pr-subset],        max_minutes: 15 }
  nightly-full:     { tag_filter: [nightly] }
  customer-replica: { tag_filter: [customer-replica] }
```

## Reports directory

Run output goes to `chart-test/reports/` when `chart-test/` exists in the
project. Otherwise it goes to `reports/` in the engine checkout. Set the
`REPORTS_DIR` environment variable to override both.
