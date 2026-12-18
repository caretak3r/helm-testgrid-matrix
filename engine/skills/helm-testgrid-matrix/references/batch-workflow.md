# Batch test — scan, generate, and run

Use for `/helm-testgrid-matrix test [chart-directory]` or "test this chart"
without a named integration. The current harness agent is the generator;
there is no nested LLM command or harness-specific runner.

Read `workflow.md` for the single-integration phases. This procedure owns
the outer loop. `test` implies headless mode: skip per-item confirmations,
not validation. An explicit `--dry-run`, diff-only, or write-only request
means generate only, with no cluster operations.

## 1. Resolve and scan once

Run workflow Phase 2 with the requested chart directory. Run
`scripts/scan-chart.sh "$chart_dir"` once. Retain the full JSON plan and
original chart profile for the whole batch; do not rescan after generating
Helm tests. Generated artifacts must not change the candidate set.

For a live run, perform Phase 10.5 once before scaffolding. A missing tool
or unavailable Docker daemon stops the batch with the concrete error.
Generate-only runs require bash >= 4, Helm, yq, and jq, but not Docker,
kind, or kubectl. Resolve chart dependencies using its existing lockfile;
if required dependencies are unavailable, report the blocker.

Run Phase 3 once. Create a unique run directory with:

```bash
mkdir -p "$project_dir/chart-test/reports"
batch_dir=$(mktemp -d "$project_dir/chart-test/reports/batch-XXXXXXXX")
```

Set `run_id` to the basename of `batch_dir`. Write the unchanged plan to
`$batch_dir/plan.json`. Start `$batch_dir/summary.json` with one row per
plan entry: `primer`, `signals`, `tier`, `status: PENDING`, `proofs: {}`,
and nullable `reason`, `scenario`, `result`. `proofs` maps each matched
signal to its required behavioral assert and observed result. Keep rows
updated after each item. An empty plan means zero tested, not PASS.

Write `$batch_dir/run-meta.yaml` using the engine's normal run shape:
`run_id`, `timestamp_utc` (UTC ISO timestamp), `num_agents: 1`,
`suite: batch`, `cluster_provider` (the `cluster.provider` of the scenarios),
`k8s_version`, `project: {name, dir}`, and `chart: {name, version}`. Use
actual chart/project metadata and the selected Kubernetes version; preserve
mixed versions (and mixed providers) as a list if generated scenarios differ.
This makes live results discoverable by testgrid.

## 2. Process every plan entry in order

Use the full `primer` path from the plan to open its Markdown file. Use a
unique scenario ID derived from the full path, replacing `/` with `-`.
Leave existing consumer artifacts untouched. Generate scenarios at
`chart-test/scenarios/$run_id/<category>/<scenario-id>.yaml` so testgrid's
category-directory discovery finds them. Put fixtures and assertions in
`chart-test/{fixtures,assertions}/$run_id/`. Keep `product.values` and
smoke-script paths relative to `project_dir`.

Helm hooks also need run-specific paths:
`$chart_dir/templates/tests/$run_id/<scenario-id>-test.yaml`. Keep them as
opt-in test artifacts; never overwrite a pre-existing path. Gate every
hook by both `chartTestSwarm.enabled` and
`chartTestSwarm.testID == "<run-id>-<scenario-id>"`, with absent values
evaluating false. Set that testID only in this item's values. Otherwise
hooks from prior items or concurrent batches would run together. Validate
this opt-in against the consumer values schema; if disallowed, use direct
scripts/engine assertions or record BLOCKED. Default chart renders must
remain unchanged.

For each entry:

1. **Cloud-only:** if `tier=authored-only`, record `AUTHORED_ONLY` with the
   cloud prerequisite. Do not generate, apply, invoke cloud CLIs, or request
   credentials. Continue. This status records an unexecuted candidate.
2. **Feasibility:** use workflow Phases 4–6 with the original profile and
   actual chart source. Record `IMPOSSIBLE` for a proven missing surface,
   or `BLOCKED` for unresolved values, missing recipes, or prerequisites.
   Cite the evidence and continue without writing artifacts for this item.
3. **Generate:** use Phases 7–10 in headless mode. Read both primer formats
   as Phase 4 specifies. Use existing engine assertions where possible.
   Include behavioral proof for **every signal in this entry's signals
   array**, not only Helm status or pod readiness. Record each signal's
   required assert in `proofs`; one scenario may contain several checks.
   Enable the chart's own feature through verified values; never substitute
   a fixture Ingress, HTTPRoute, or application image for the target surface.
   Supporting addon fixtures are allowed. If any selected signal lacks a
   recipe or check, record BLOCKED for the entry and name that signal;
   do not report the other signals as covering it.
   For generated `ingress-routes-traffic` checks, set the existing `retries`
   field to 5 unless the user explicitly selected a value (including 0).
   Keep the declared `timeout` as the convergence budget. A Ready backend
   does not mean its asynchronous ingress controller has reconciled yet;
   bounded probes must still reach the exact expected status.
4. **Validate:** run `helm lint` and `helm template` against the chart with
   the generated values; validate the scenario against
   `$SKILL_DIR/engine/templates/scenario.schema.json` using check-jsonschema
   (included in the existing Python runtime). Inspect the rendered feature,
   backend references, and enabled class/annotations. An invalid scenario
   or render is `BLOCKED`, with the exact command and diagnostic. Continue;
   do not repair the product chart. For ingress, confirm the asserted
   Ingress is rendered by the product chart before invoking the runner.
5. **Generate-only:** record `GENERATED` and the scenario path. Continue.
   This is not a test pass. Skip Phases 10.5–13 for this item.
6. **Run:** use the existing runner as described below. Derive the verdict
   from this invocation's `result.yaml`, not the process exit code alone.
   Record the artifact path and continue after failure.

## 3. Run each local scenario in isolation

Choose a unique lowercase batch token and an incrementing numeric index.
Set `cluster_name=helm-testgrid-matrix-<token>-<index>`. Before starting an item,
check `kind get clusters` successfully and refuse to reuse an existing
cluster with that exact name. A failed check is a blocker, not absence.

For MetalLB, use a dedicated Docker bridge instead of the shared `kind`
network: otherwise independent clusters can advertise the same VIP and
answer each other's probes. Before cluster creation, successfully list
Docker networks and refuse an existing network with this item's name.
Create a bridge named `$cluster_name` with Docker label
`helm-testgrid-matrix.owner=$cluster_name`; record its returned network ID only
after creation succeeds. Set `network_name` to that name for this item;
use `network_name=kind` for other entries. Docker assigns the dedicated
bridge its own subnet; the MetalLB assertion verifies ownership, exact
pool membership, and HTTP from outside Kubernetes on that bridge.

```bash
PROJECT_DIR="$project_dir" REPORTS_DIR="$batch_dir" \
  CLUSTER_NAME="$cluster_name" KEEP_CLUSTER=0 KEEP_ON_FAILURE=0 \
  KIND_EXPERIMENTAL_DOCKER_NETWORK="$network_name" \
  bash "$SKILL_DIR/engine/scripts/run-scenario.sh" "$scenario"
```

Capture the exit status without aborting the outer loop. Read the exact
report directory printed by this invocation; do not search for a previous
passing result. Require final `status: PASS`, exit code 0, and an actual
PASS for every signal's required behavioral assert in `proofs`. An absent
result or skipped required check is BLOCKED with its reason. A failing
result or nonzero exit is FAIL; preserve logs and repro command. Never
promote PARTIAL, SKIP, or INTERRUPTED to PASS. Read per-assert statuses,
record the observed status for every required signal, and retain the
exact result/notes references that support each proof.

The runner removes its cluster on success and failure. Verify removal
before continuing. For MetalLB, then remove only the network ID recorded
from this invocation's successful create and verify it is gone. Stop and
report exact remaining resources if either cleanup fails; do not force
removal of other containers or networks. On interruption, stop dispatching,
clean up only this item's recorded resources, mark it INTERRUPTED, and
leave unattempted rows PENDING. Never delete resources by prefix or reuse
a customer's cluster or bridge. Generate-only runs create no networks.

## 4. Report and stop

Update every completed row in `summary.json` with its status, evidence or
reason, scenario path, and result path when one exists. Reconcile row count
with `plan.json`; a missing row or PENDING row means the batch is incomplete.

For a live batch with result artifacts, build the dashboard once:

```bash
PROJECT_DIR="$project_dir" REPORTS_DIR="$project_dir/chart-test/reports" \
  SCENARIOS_DIR="$project_dir/chart-test/scenarios/$run_id" \
  bash "$SKILL_DIR/engine/scripts/build-dashboard.sh" "$run_id"
```

Use this same `$run_id` for the generated scenario subtree. Link the raw
batch directory even if the dashboard fails or is unavailable. Skip
dashboard generation in generate-only mode. Record lessons using Phase 13
for attempted live scenarios.

Show one table: primer, status, reason, artifact path. Give tested PASS/FAIL
counts separately from BLOCKED, IMPOSSIBLE, AUTHORED_ONLY, GENERATED,
INTERRUPTED, and PENDING counts. For live runs, report failure/incomplete
whenever a local item did not pass; cloud-only entries are explicitly
untested. Generate-only runs report generation outcomes, never test
passes. No fixes, cloud provisioning, or values-map persistence in this step.
