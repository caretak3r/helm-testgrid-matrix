# Workflow — authoritative procedure

SKILL.md is the slim dispatcher; this file is the full procedure. Execute
phases in order. Halt at the first FAIL or IMPOSSIBLE verdict.

## Phase 1 — parse intent

From the user prompt, extract:
- `action` — one of: `test`, `scan`, `new`, `run`, `swarm`, `dashboard`, `init`, `status`
- `integration` — for `new`: must match a primer filename (sans `.md`)
  under `references/integrations/<category>/`. Run
  `find references/integrations/ -name '*.md' -type f` to get the live
  list — that directory tree is the source of truth, NOT a
  hardcoded list. If the requested integration has no primer, report the
  available ones and stop.
- `scenario_id` — for `run`
- `suite` — for `swarm` (`pr-subset` / `nightly-full` / `customer-replica`)
- `mode` — `write & run` (default), or `write only` / `diff-only` /
  `--dry-run` to stop after writing artifacts

If `action=new` without an integration, ask which one (offer the live list).
If `action=scan`, do Phase 2, then go to **Scan** at the end of this file.
If `action=test` (or "test this chart" without an integration), follow
`batch-workflow.md` instead. `--yes` or `CTS_NON_INTERACTIVE=1` selects
headless execution for any generating action; preserve an explicit
`--dry-run` / write-only mode.

## Phase 2 — locate chart

Run `scripts/locate-chart.sh "${chart_directory:-$PWD}"`. Use an explicit
chart directory when supplied; otherwise walk up from CWD. The result is
`{chart_dir, name, version, project_dir, has_chart_test}`. If no chart is
found, stop and report the attempted path.

## Phase 3 — scaffold chart-test/ if missing

Run `scripts/scaffold-chart-test.sh "$project_dir"`. Idempotent. Creates
`chart-test/{scenarios,fixtures,assertions,reports}/` + `helm-testgrid-matrix.yaml`
+ `.gitignore`. Tell the user what was created.

## Phase 4 — load integration primer (action=new only)

Read the exact primer at `references/integrations/<primer>.md`. Accept
both shipped formats:

- Legacy: **Cluster preinstall**, **Feasibility checklist for the consumer
  chart**, **Standard values-override pattern**, **Standard helm-test
  pattern**, **Common failure modes**.
- Current: **What**, **When**, **How**, install instructions in **Cluster
  preinstall** or **Cluster prerequisites**, **Variants**, **Assertions**,
  **Known gotchas**.

For current primers, derive requirements from these sections and cite the
source for each feasibility decision. Read the actual chart values and
templates; primer examples describe a sample chart, not the target chart.
If install, values wiring, or behavioral proof cannot be established,
report the missing recipe as a blocked item rather than filling in guesses.

## Phase 5 — introspect chart

Run `scripts/introspect-chart.sh "$chart_dir"`. Emits a JSON profile:

```json
{
  "chart_dir": "...", "name": "...", "version": "...",
  "pod_owning_kinds": ["Deployment"],
  "kinds": ["Deployment", "Ingress", "Service"],
  "signals": ["ingress", "load-balancer", "workload"],
  "templates": [{
    "path": "...", "kind": "Deployment",
    "has_volumes_block": true, "volumes_value_driven": false,
    "has_volume_mounts": true, "volume_mounts_value_driven": false,
    "pod_annotations_value_driven": true, "pod_labels_value_driven": true,
    "env_value_driven": true, "host_network": false
  }],
  "already_has_helm_tests": false,
  "values_keys": ["replicaCount", "image", ...],
  "tls_references_found": false
}
```

`kinds` lists every kind in the template source, including kinds that the
default values disable. `signals` is the input to **Scan**.

### Draft the values map for `init` only

Use the project-relative `values_map` path from the v2 config. The default
is `chart-test/values-map.yaml`. If the file exists, keep it and finish
`init` without another prompt.

Run `scripts/introspect-chart.sh "$chart_dir" --values-map` with `uv`.
It prints a v1 YAML draft to stdout and ambiguous choices to stderr.
Check each path against the chart defaults and template source. Ask the
user to confirm **all ambiguous paths in one request**. Move only the
confirmed choices from `unsupported` to `intents`. Keep all other gaps
with their reasons. In headless mode, leave ambiguous paths unresolved.
Save the map once, validate it against `engine/templates/values-map.schema.json`,
and finish `init`. Do not start a cluster. The CLI `init` command already
creates this draft. Do not repeat its review.

## Phase 6 — feasibility verdict

Walk every requirement in the primer's feasibility checklist against the
profile, or derive it from the current primer sections as Phase 4 specifies.

| Profile field | Common check phrasing |
|---|---|
| `pod_owning_kinds` | "has at least one pod-owning kind" |
| `templates[].volumes_value_driven` | "volume blocks are value-driven" |
| `templates[].volume_mounts_value_driven` | "volume mounts are value-driven" |
| `templates[].pod_annotations_value_driven` | "pod annotations configurable" |
| `templates[].pod_labels_value_driven` | "pod labels configurable" |
| `templates[].env_value_driven` | "env vars configurable" |
| `templates[].host_network` | "no host networking" (must be false) |
| `tls_references_found` | "already references TLS / certs" |
| `already_has_helm_tests` | "no existing helm tests" |
| `values_keys` | "exposes <X> via values.yaml" |

Algorithm:
1. Any failed `Required:` check → **IMPOSSIBLE**; do not proceed
2. Collect failed `Soft:` checks as caveats
3. No caveats → **POSSIBLE**; else → **POSSIBLE-WITH-CAVEATS**

For IMPOSSIBLE: report which checks failed (cite the profile fields), the
minimal chart change that would unblock, generate NOTHING, touch NO cluster.

An unresolved values mapping is a blocked item, not an unsupported feature
or permission to guess. Report the exact unresolved path.

## Phase 7 — generate values override

Plan `chart-test/fixtures/<integration>-integration-values.yaml` from the
primer's values pattern or **How** section. Map each field to the actual
chart values and templates, including nested paths; top-level
`values_keys` alone is not sufficient. Cite the verified path. Add
`chartTestSwarm.enabled: true` only when generating gated Helm hooks and
the consumer values schema permits it. Keep the chart's `values.yaml`
unchanged.

For ingress tests, enable the target chart's own Ingress and set its class,
host, TLS, and annotations through verified values paths. Render using
these overrides and confirm that the Ingress backend references the
chart's Service. Keep the chart's application image and backend intact.
A handwritten replacement Ingress is not proof of chart compatibility.

## Phase 8 — choose assertions; generate Helm tests only when needed

Choose one assertion path:

1. Reuse engine assertions when they already prove the required behavior.
   Skip Phase 8.5 and remove the template's smoke-script placeholder.
2. If **Assertions** specifies direct probes, plan an executable consumer
   script under `chart-test/assertions/`. Adapt the primer's commands to
   `$RELEASE`, `$NAMESPACE`, and `$KUBE_CONTEXT`, preserve error handling,
   and reference it with `type: smoke-script`. It must return nonzero for
   failed or missing proof and emit the assertion output contract. Skip
   the Helm wrapper in Phase 8.5.
3. If the primer supplies a Helm-test pattern, plan the gated manifest at
   `chart/templates/tests/<integration>-integration-test.yaml`, then use
   the wrapper in Phase 8.5. For these manifests:

- Gate the entire manifest with
  `{{- if (default dict .Values.chartTestSwarm).enabled }} … {{- end }}`
  so absent test values leave normal installs unchanged.
- Annotate `helm.sh/hook: test`, `helm.sh/hook-delete-policy: hook-succeeded`.
- Exit nonzero on failed checks; make `helm test --logs` expose the reason.
- Render both with and without test values to check opt-in behavior.

## Phase 8.5 — generate the smoke-script

Write `chart-test/assertions/<integration>-integration-helm-test.sh`, chmod +x:
```bash
#!/usr/bin/env bash
set -euo pipefail
helm test "$RELEASE" -n "$NAMESPACE" --logs --timeout 5m
```

## Phase 9 — generate scenario.yaml

Write `chart-test/scenarios/<integration>-integration.yaml` from
`assets/_scenario.yaml.tmpl`. Placeholder → source map:

| Placeholder | Source |
|---|---|
| `${SCENARIO_ID}` | `<integration>-integration` |
| `${SCENARIO_NAME}` | human title from primer + chart name |
| `${SCENARIO_DESC}` | one-paragraph rationale (you write it) |
| `${INTEGRATION}` | integration name |
| `${PRODUCT_CHART_PATH}` | rel path project_dir→chart_dir, `./`-prefixed |
| `${PRODUCT_RELEASE}` | chart name, kebab-case |
| `${PRODUCT_NAMESPACE}` | same as release |
| `${GENERATED_AT}` | `date -u +%Y-%m-%dT%H:%M:%SZ` |

Use the primer's verified installation recipe, expressed in the scenario
schema. Most primers use `cluster.preinstall`; Cilium instead uses
`cluster.cni` and a dedicated `cluster.config`. Preserve these requirements,
not sample product paths or placeholder credentials. Set `${CATEGORY}`
from the primer's directory. For `${TIER}`, use the plan when present;
for direct `new`, look up the exact primer path in
`references/signals.yaml.authored_only` (`authored-only` when listed,
otherwise `live`). Authored-only requests stop at generation; headless
mode does not authorize cloud execution. Add
`generated_by: { by: helm-testgrid-matrix-skill, integration, at, skill_version }`.

## Phase 10 — review planned changes, then write

Phases 7–9 describe planned artifacts. Review their complete diff before
writing; keep existing consumer files and product behavior intact. Prefer
the engine's behavioral assertions over new Helm test hooks when they
already exercise the integration.

Interactive mode: offer write & run, write only, or abort. Write only
after the user confirms.

Headless mode (`--yes` or `CTS_NON_INTERACTIVE=1`): review the same diff,
record the selected mode, then write without a prompt. `--dry-run`,
diff-only, and write-only still write artifacts but skip all cluster
operations. Headless mode does not authorize cloud operations, chart fixes,
or destructive overwrites of existing consumer work.

## Phase 10.5 — preflight (before any cluster work)

STOP at first failure; surface the install command; do NOT enter Phase 11.

```bash
docker info >/dev/null 2>&1 \
  || { echo "ERROR: Docker daemon not running. Start Docker Desktop / colima / orbstack."; exit 1; }
for bin in kind kubectl helm yq jq; do
  command -v "$bin" >/dev/null 2>&1 \
    || { echo "ERROR: '$bin' not installed. brew install $bin"; exit 1; }
done
# warn if <5GB free for the ~1GB kind node image
# reuse existing 'helm-testgrid-matrix' cluster unless KEEP_CLUSTER semantics say otherwise
```

Report each as `✓ <tool> <version>` / `✗ <tool> missing`. This is the
helm-testgrid-matrix equivalent of helm-swarm-test's `make verify` gate.

## Phase 11 — spin up kind + run scenario (write & run only)

```bash
PROJECT_DIR="$project_dir" \
  bash "$SKILL_DIR/engine/scripts/run-scenario.sh" \
       "$project_dir/chart-test/scenarios/<id>.yaml"
```

Drives the engine pipeline: `cluster-up.sh` (idempotent) → `apply-scenario.sh`
(preinstalls in order) → `helm upgrade --install` with the override values
and `--wait` → each `asserts[*]` via `engine/asserts/<type>.sh`.

Results: `$project_dir/chart-test/reports/scenario-<id>-<ts>/result.yaml`
plus `logs/`. By default, the runner removes the cluster on early failure or interruption. To retain it for diagnosis on FAIL, set `KEEP_ON_FAILURE=1` before the run and leave `KEEP_CLUSTER=1` (the default for success and failed assertions)
— tell the user the `kubectl --context kind-<CLUSTER_NAME>` context (default `kind-helm-testgrid-matrix-default`) +
namespace to triage.
With `--profile`, the runner deletes the scenario namespace it created even on FAIL, while the dispatcher keeps the shared cluster between scenarios and deletes it on exit.

## Phase 12 — update testgrid + show dashboard

```bash
PROJECT_DIR="$project_dir" \
  bash "$SKILL_DIR/engine/scripts/build-dashboard.sh"
```

Dashboard at `$project_dir/chart-test/reports/dist/index.html`. Print the
`open` (macOS) / `xdg-open` (Linux) command.

## Phase 13 — write lessons-learned

Append a YAML stanza to
`$project_dir/chart-test/reports/scenario-<id>-<ts>/lessons-learned.yaml`:
pitfalls to pre-load next time, off-spec chart shapes, engine workarounds
used. If the same pitfall recurs across 3+ runs against different charts,
escalate it into the relevant `references/integrations/<category>/<name>.md` primer.

This is the helm-testgrid-matrix equivalent of helm-swarm-test's
`lessons-learned.md` + `capability-matrix-delta.yaml`.

## Scan — plan the integrations (action=scan)

Run `scripts/scan-chart.sh "$chart_dir"`. It joins the Phase 5 profile with
`references/signals.yaml` and prints a JSON plan:

```json
{
  "chart": "...", "version": "...",
  "kinds": ["Deployment", "Ingress", "Service"],
  "signals": ["ingress", "load-balancer", "workload"],
  "integrations": [
    {"primer": "ingress-controllers/kong", "signals": ["ingress"], "tier": "live"},
    {"primer": "networking/ingress-lb/azure-lb", "signals": ["ingress", "load-balancer"], "tier": "authored-only"}
  ]
}
```

Show the plan to the user as a table: primer, signals, tier. Then stop. To
test one entry, run `new <integration>` with the last path segment of its
`primer`.

- `tier: live` — the integration can run on kind.
- `tier: authored-only` — the integration needs a real cloud. Never report
  it as tested from a kind run.
- The scan is a heuristic over template source. A signal means "the chart
  has this surface", not "the chart supports this integration". Phase 6
  gives the feasibility verdict for each integration.

When you add a primer, add it to `references/signals.yaml` in the same
change. `engine/scripts/tests/chart-scan.bats` fails if you do not.

## Execution notes

- If `$SKILL_DIR/engine/` is missing (dev mishap), run
  `scripts/sync-engine.sh` to repopulate from the canonical source.
- Engine preflight inside `run-scenario.sh` errors clearly on missing
  yq/jq/kind/helm — don't auto-install, tell the user.
- If `uv` is missing, `build-dashboard.sh` warns + exits 0; the run itself
  is unaffected. Tell the user `brew install uv` to render the dashboard.
