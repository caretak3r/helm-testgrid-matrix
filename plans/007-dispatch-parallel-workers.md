# Plan 007: Real parallelism in `dispatch-swarm.sh --run` — worker pool with per-scenario kubeconfig

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 50d46e85..HEAD -- engine/scripts/dispatch-swarm.sh engine/scripts/run-scenario.sh engine/scripts/cluster-up.sh engine/scripts/cluster-down.sh`
> Plan 005 (result-emit.sh) and plan 006 (a small hunk in the dry-run block)
> are EXPECTED to have landed — their diffs are not drift. Anything else
> touching the `--run` execution loop or the kubeconfig handling: compare the
> "Current state" excerpts before proceeding; on a mismatch, STOP.

## Status

- **Bead:** chart-test-swarm-bqf
- **Priority**: P1
- **Effort**: L
- **Risk**: MED (the default path is unchanged; parallelism is opt-in)
- **Depends on**: plans/005-result-yaml-mechanical-writer.md (atomic run-level
  summary writes — REQUIRED, do not start before it lands)
- **Category**: perf
- **Planned at**: commit `50d46e85`, 2026-07-29

## Why this matters

The sealed full suite is 103 scenarios and took 1h47m because `--run`
executes them strictly sequentially, even though the dispatcher already
partitions scenarios into NUM_AGENTS buckets for agent briefs. The
collision-free groundwork already exists: per-scenario cluster names are
RUN_ID-slug-scoped, and engine kubectl/helm calls are context-pinned. The two
real blockers are (a) `run-scenario.sh` mutates the process-GLOBAL kubeconfig
current-context per scenario, and (b) the run-level result.yaml assumes a
single writer. (b) is solved by plan 005. This plan solves (a) with
per-scenario private KUBECONFIG files and turns the NUM_AGENTS argument into
an actual worker count. Default stays 1 — existing behavior byte-identical.

## Current state

- `engine/scripts/run-scenario.sh`:
  - Lines 68-77: saves the global current-context at startup and restores it
    via an EXIT trap:

    ```bash
    ORIGINAL_KUBE_CONTEXT="$(kubectl config current-context 2>/dev/null || echo "")"
    restore_original_context() { ... kubectl config use-context "$ORIGINAL_KUBE_CONTEXT" ... }
    trap 'restore_original_context' EXIT
    ```

  - Lines 194-204: `KUBE_CONTEXT` is derived and exported, and wrappers pin
    every engine call:

    ```bash
    KUBE_CONTEXT="${KUBE_CONTEXT:-$(scenario_context)}"
    export KUBE_CONTEXT
    export HELM_KUBECONTEXT="$KUBE_CONTEXT"
    kubectl_ctx() { kubectl --context "$KUBE_CONTEXT" "$@"; }
    helm_ctx()    { helm --kube-context "$KUBE_CONTEXT" "$@"; }
    ```

  - Lines 855-860: after cluster-up, the GLOBAL current-context is switched —
    this is the parallelism blocker (two concurrent scenarios race on the
    shared `~/.kube/config`):

    ```bash
    CTS_NO_CONTEXT_RESTORE=1 bash "$SCRIPT_DIR/cluster-up.sh" ...
    kubectl config use-context "$KUBE_CONTEXT" >/dev/null 2>&1 \
      || fail cluster-up "unable to switch to kube context '$KUBE_CONTEXT'"
    ```

    The global switch exists so CONSUMER assert/smoke scripts that call bare
    `kubectl` (without `--context`) hit the scenario cluster.
  - Lines 935-940: consumer asserts get `RELEASE`, `NAMESPACE`,
    `PROJECT_DIR`, `ASSERT_INDEX`, `SCENARIO` exported (KUBE_CONTEXT is
    exported earlier at line 195).
- `engine/scripts/dispatch-swarm.sh`:
  - Lines 84: `NUM_AGENTS="${NUM_AGENTS:-${3:-2}}"` — the positional exists
    but only affects brief generation today (round-robin BUCKETS at 380-388).
  - Lines 467-546 (`--run` phase setup): `_RUN_SLUG` via `cts_run_id_slug`,
    `KEEP_CLUSTER=0` exported, `_CREATED_CLUSTERS` array + `_cleanup_created_clusters`
    (deletes ONLY recorded names — the VAL-E2E-010 contract), INT/TERM trap,
    `_write_run_result_yaml` (plan 005 replaces its internals with
    `result_write_run_summary`; the call sites remain).
  - Lines 548-620: the sequential loop: per scenario, compose
    `chart-test-swarm-${_RUN_SLUG}-${_RUN_IDX}`, guard with
    `cts_check_cluster_name`, record in `_CREATED_CLUSTERS` BEFORE creating,
    run `run-scenario.sh` with `env CLUSTER_NAME=... KEEP_CLUSTER=0 ...`,
    read status from the scenario's result.yaml, classify
    (PASS/FAIL/SKIP|INTERRUPTED at 598-603), call `_write_run_result_yaml`,
    ensure teardown via `cluster-down.sh`.
  - Lines 624-646: final summary + `_cleanup_created_clusters` + trap reset.
- kind natively honors the `KUBECONFIG` env var for `create cluster` /
  `delete cluster` / `get clusters`, as do kubectl and helm — a private
  KUBECONFIG per scenario process makes ALL of it (including bare `kubectl`
  in consumer scripts) hit the right cluster with zero global state.
- Conventions: bash >= 4 enforced (dispatch-swarm.sh:74-80); `wait -n` needs
  bash >= 4.3 — fine on brew bash 5.x (macOS dev) and ubuntu-latest, but
  note it in the preflight comment. CI is ubuntu-latest only. Vendored copy
  synced via `engine/skills/chart-test-swarm/scripts/sync-engine.sh`.

## Commands you will need

| Purpose | Command | Expected on success |
|---------|---------|---------------------|
| Shell tests | `bats engine/scripts/tests engine/asserts/tests` | all pass |
| Shell lint | `shellcheck engine/scripts/*.sh engine/scripts/lib/*.sh engine/asserts/*.sh` | exit 0 |
| Python tests (canary) | `uv run --directory engine/testgrid pytest -n 2` | all pass |
| Live smoke, sequential (baseline) | `bash engine/scripts/dispatch-swarm.sh examples/sample-product-chart pr-subset 1 par-seq --run` | completes; run-level result.yaml PASS counts |
| Live smoke, parallel | `bash engine/scripts/dispatch-swarm.sh examples/sample-product-chart pr-subset 2 par-2 --run` | same statuses as baseline; no orphan clusters |
| Orphan check | `kind get clusters` | no `chart-test-swarm-par-*` entries after runs |
| Re-sync vendored engine | `engine/skills/chart-test-swarm/scripts/sync-engine.sh && ... --check` | in sync |

Live smokes need Docker + kind on the machine; if unavailable, mark the live
verification as NOT RUN in your report — do not claim it.

## Scope

**In scope** (the only files you should modify/create):
- `engine/scripts/dispatch-swarm.sh` (the `--run` phase)
- `engine/scripts/run-scenario.sh` (private-kubeconfig mode; global-context
  code removal)
- `engine/scripts/tests/` (new bats file for the worker pool; extend
  cluster-lifecycle coverage)
- `engine/skills/chart-test-swarm/engine/**` (via sync-engine.sh only)
- `plans/README.md` (status row)

**Out of scope** (do NOT touch):
- `test_cmd.py` — its shared-cluster mode stays sequential by design.
- `cluster-up.sh` / `cluster-down.sh` — Step 1 verifies they are
  KUBECONFIG-clean; if they need edits, STOP first and report what you found.
- Dashboard/watch code — plan 005 made run-level writes atomic; the watcher
  consumes the same file.
- Agent-brief generation (buckets stay as they are; the pool reuses the
  bucket partition).

## Git workflow

- Branch: `advisor/007-dispatch-parallel-workers`
- Conventional commits, repo style (e.g.
  `fix(dispatch): scope --run cleanup to invocation-recorded clusters (7t1, P1)`).
  Suggested: `feat(dispatch): NUM_AGENTS-wide worker pool for --run; private per-scenario kubeconfig`
- No Claude/AI attribution trailers or session URLs.
- Do NOT push or open a PR — operator handles delivery.
- Every engine-touching commit includes the re-synced vendored copy.

## Steps

### Step 1: Verify the KUBECONFIG assumption in cluster scripts

Read-only recon inside the task:

```bash
grep -n 'KUBECONFIG' engine/scripts/cluster-up.sh engine/scripts/cluster-down.sh engine/scripts/run-scenario.sh
grep -n 'kubeconfig' engine/scripts/cluster-up.sh
```

Expected: neither cluster script explicitly overrides or unsets `KUBECONFIG`
(kind/kubectl inherit it from the environment). If either script writes to an
explicit `--kubeconfig` path or unsets the var, STOP — the private-kubeconfig
design needs their cooperation and this plan must be revised.

**Verify**: the greps show no KUBECONFIG override; record the output in your
report.

### Step 2: Private-kubeconfig mode in `run-scenario.sh`

Add near the top (after `CLUSTER_NAME` is set, before the
`ORIGINAL_KUBE_CONTEXT` block at line 68):

```bash
# CTS_PRIVATE_KUBECONFIG=1: operate against a private kubeconfig file instead
# of the user's global one. Everything (kind, kubectl, helm, consumer assert
# scripts calling bare kubectl) inherits it via the exported KUBECONFIG env.
# This is what makes concurrent scenarios safe (plan 007).
if [ "${CTS_PRIVATE_KUBECONFIG:-0}" = "1" ]; then
  export KUBECONFIG="${CTS_KUBECONFIG_PATH:?CTS_PRIVATE_KUBECONFIG=1 requires CTS_KUBECONFIG_PATH}"
  : > "$KUBECONFIG"
fi
```

Then gate the global-context save/restore on the mode: in private mode, skip
recording `ORIGINAL_KUBE_CONTEXT` and skip installing the restore trap (the
"global" file is private; there is nothing to protect). The
`kubectl config use-context` at line 859 needs NO change — in private mode it
mutates the private file, which is exactly right; in default mode behavior is
unchanged.

Add a bats case (extend `engine/scripts/tests/cluster-lifecycle.bats` or a
new file, following its stubbing pattern): with `CTS_PRIVATE_KUBECONFIG=1`
and a stubbed kind/kubectl, assert the user-level kubeconfig
(`$HOME/.kube/config` in the test sandbox) is never written.

**Verify**: `bats engine/scripts/tests` all pass;
`shellcheck engine/scripts/run-scenario.sh` exit 0. Existing sequential
behavior untouched: run the baseline live smoke if Docker is available.

### Step 3: Worker pool in the `--run` phase

Keep the current sequential block as the `NUM_AGENTS=1` path (zero-diff
default). When `NUM_AGENTS > 1`:

- Partition `MATCHED` into `NUM_AGENTS` bucket files (reuse the round-robin
  logic shape from lines 380-388, but write each bucket to
  `$RUN_DIR/worker-$n/scenarios.txt` — worker state must be FILES, not shell
  arrays: arrays do not cross the subshell boundary).
- Launch each worker as a background subshell that loops its
  `scenarios.txt`; per scenario it:
  - composes the cluster name `chart-test-swarm-${_RUN_SLUG}-w${n}-${idx}`
    (guard with `cts_check_cluster_name`, unchanged);
  - appends the name to `$RUN_DIR/worker-$n/clusters.txt` BEFORE creating
    (the crash-safe recording contract, mirroring `_CREATED_CLUSTERS`);
  - runs `run-scenario.sh` with `CTS_PRIVATE_KUBECONFIG=1
    CTS_KUBECONFIG_PATH=$RUN_DIR/worker-$n/kubeconfig-$idx`, output redirected
    to `$RUN_DIR/worker-$n/scenario-$idx.log` (no interleaved stdout);
  - reads status from the scenario result.yaml (same logic as the sequential
    path — extract that status-read into a small function first so both
    paths share it);
  - appends `id=status` to `$RUN_DIR/worker-$n/results.txt`;
  - tears down its cluster (same `cluster-down.sh` + `kind delete` fallback
    as the sequential path, with the private KUBECONFIG exported).
- Parent: after launching, loop `wait -n` until all workers exit; after each
  completion (and on a coarse poll if you prefer, but `wait -n` is enough),
  merge all `worker-*/results.txt` and call the plan-005 summary writer so
  the dashboard sees progress. Final merge after the last worker.
- Cleanup/signals: `_cleanup_created_clusters` must now read
  `$RUN_DIR/worker-*/clusters.txt` (plus the sequential array for the N=1
  path). The INT/TERM trap kills the worker PIDs (`kill -- -$$` is too blunt;
  record worker PIDs and kill them explicitly), then runs the file-based
  cleanup.
- Update the usage banner: NUM_AGENTS now also sets `--run` concurrency;
  add one sentence of capacity guidance (each worker = one kind cluster;
  2-3 is a sensible laptop maximum; ubuntu-latest CI should stay at 1-2).
- Note `wait -n` requires bash >= 4.3 next to the existing VAL-ENGINE-039
  preflight comment.

**Verify** (hermetic): new `engine/scripts/tests/dispatch-parallel.bats` with
a stub `run-scenario.sh` (via a PATH/SCRIPT_DIR shim following the existing
dispatch bats patterns) that sleeps briefly and writes a result.yaml:
- 2 workers × 4 scenarios → all 4 in the merged run-level result.yaml, PASS
  counts correct;
- overlap proof: stub records start/end timestamps; assert at least one pair
  overlaps;
- SIGTERM mid-run → no stub "cluster" (marker files) left behind, run-level
  result.yaml still parses (atomicity from plan 005);
- `NUM_AGENTS=1` → the worker-pool code path is NOT taken (assert no
  `worker-1/` directory).

### Step 4: Live validation (requires Docker + kind)

Run the baseline and parallel live smokes from the commands table
(sequential `pr-subset` then 2-worker `pr-subset`). Compare: same per-scenario
statuses; `kind get clusters` empty of `chart-test-swarm-par-*` afterwards;
`docker ps -a` shows no leftover kind containers from these runs. While the
2-worker run is executing, open the run-level `result.yaml` a few times and
confirm it always parses (`yq '.' `).

**Verify**: both runs complete with identical status sets; orphan checks
clean. If Docker is unavailable, state NOT RUN in the report.

### Step 5: Sync vendored engine, full gates

sync-engine.sh + `--check`; commit canonical + vendored together; run all
gates.

## Test plan

- `engine/scripts/tests/dispatch-parallel.bats` (Step 3 cases — the overlap
  proof is the load-bearing one: it fails against the sequential-only code).
- Private-kubeconfig bats case (Step 2).
- Existing suites (`cluster-lifecycle.bats`, `cloud-authored-dispatch-guards.bats`,
  `aggregate.bats`) must pass unchanged — they exercise the N=1 path.
- Live 2-worker smoke per Step 4.

## Done criteria

- [ ] `bats engine/scripts/tests engine/asserts/tests` exits 0, incl. the two new suites
- [ ] `shellcheck engine/scripts/*.sh engine/scripts/lib/*.sh engine/asserts/*.sh` exits 0
- [ ] `uv run --directory engine/testgrid pytest -n 2` exits 0 (canary — no Python changes expected)
- [ ] With `NUM_AGENTS=1`, `git diff`-level behavior of the `--run` loop is unchanged (sequential path intact, no `worker-*` dirs created)
- [ ] Live: 2-worker run statuses match sequential baseline; `kind get clusters` shows no leftovers (or NOT RUN stated)
- [ ] `sync-engine.sh --check` → in sync
- [ ] `plans/README.md` status row updated

## STOP conditions

Stop and report back (do not improvise) if:

- Plan 005 has not landed (`ls engine/scripts/lib/result-emit.sh` fails) —
  this plan's multi-writer merge depends on its atomic writer.
- Step 1's grep shows `cluster-up.sh`/`cluster-down.sh` overriding
  KUBECONFIG.
- The dashboard `--watch` shows corrupted or partially-written state while a
  2-worker run is live — that means the plan-005 atomicity contract does not
  hold in practice; do not paper over it with sleeps.
- Any orphan cluster or container survives the SIGTERM bats case or the live
  smoke — the VAL-E2E-010 cleanup contract is non-negotiable.
- You find yourself adding a lock file, flock, or retry loop around the
  run-level result.yaml — that signals the single-merger design has drifted
  into multi-writer; re-read Step 3 (only the PARENT writes the summary).
- Docker resource exhaustion makes 2-worker runs flaky on the dev machine —
  report measured behavior; do not raise timeouts blindly.

## Maintenance notes

- `test_cmd.py`'s `parallelism` parameter (accepted, currently ignored) can
  be wired to this later by delegating `test` execution to the dispatcher —
  or removed; either way it is a follow-up bead, not this plan.
- The per-worker directory layout (`worker-N/{scenarios,clusters,results}.txt`
  + logs) is now part of the run-dir shape; the dashboard collector ignores
  unknown directories today — if a future collector walks the run dir
  wholesale, teach it to skip `worker-*/`.
- Reviewer focus: signal handling (worker PID kill list + file-based cluster
  cleanup), the recorded-before-created invariant, and that the N=1 path is
  byte-identical to before.
- Capacity guidance belongs in README (root) once this proves out on a real
  103-scenario run — measure, then document (expected: ~2x at N=2 given
  cluster-up dominates; do not promise numbers unmeasured).
