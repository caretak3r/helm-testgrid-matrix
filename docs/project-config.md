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

## Project discovery

The commands find the project directory in different ways.

- `new`, `list`, `generate pick`, `test`, `run`, and `fix` use
  `--project-dir`, then the `PROJECT_DIR` environment variable. Then they walk
  up from the current directory to the first one that holds
  `helm-testgrid-matrix.yaml`. If they find none, they exit with 2 and print
  `no helm-testgrid-matrix.yaml found in <cwd> or its parent directories`.
- `dashboard` uses the same search order. If it finds no project, it does not
  stop. It builds the dashboard from the reports directory of the engine
  checkout (see Reports directory).
- `init` uses `--project-dir`, or else the current directory. It looks for
  `Chart.yaml` at `.` and `chart/`, or at the `--chart` path. If it finds none,
  it exits with 2 and prints `no Chart.yaml found at <path>. Pass --chart PATH.`
- Scenario scripts walk up from the scenario file. They stop at the first
  directory that holds `helm-testgrid-matrix.yaml`. `test` sets `PROJECT_DIR`
  for them.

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
`suite '<name>' not defined or has empty tag_filter`. `test` exits with 1. The
suite name `all` needs no entry for `run`. It selects every scenario file.
`test` has no `all` suite. Omit `--suite` to run every scenario.

### Missing config file

If the file is absent, `dispatch-swarm.sh` stops with
`no helm-testgrid-matrix.yaml at <path>`. `test --suite` with no file stops with
the suite error above. If the project has the old name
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

The `--reports-dir` option sets the reports directory. Otherwise the
`REPORTS_DIR` environment variable sets it. Otherwise `test`, `run`, `fix`, and
`dashboard` use `chart-test/reports/` in the project. The project comes from
the discovery rule above. If the project has no `chart-test/` directory, they
use `reports/` in the engine checkout. `dashboard` also uses `reports/` in the
engine checkout when it finds no project.
