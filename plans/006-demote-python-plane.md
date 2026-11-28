# Plan 006: One owner for scenario discovery — `test` resolves suites through dispatch

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 50d46e85..HEAD -- engine/scripts/dispatch-swarm.sh engine/testgrid/src/chart_test_swarm/commands/test_cmd.py`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition — EXCEPT the known case called out
> in "Why this matters" (the standalone nightly-full bug fix), which is
> expected and not drift.

## Status

- **Bead:** chart-test-swarm-4hw
- **Priority**: P1
- **Effort**: M
- **Risk**: MED
- **Depends on**: none (soft-ordering note: a standalone bug bead for the
  nightly-full suite mismatch may land before this plan — see below)
- **Category**: tech-debt
- **Planned at**: commit `50d46e85`, 2026-07-29

## Why this matters

Two code paths independently define what a "suite" means. The Bash dispatcher
resolves suite names through the project config's `tag_filter`; the Python
`test` command treats the suite NAME itself as a literal scenario tag. With
the shipped sample config, `chart-test-swarm test --suite nightly-full`
matches ZERO scenarios (they are tagged `nightly`, not `nightly-full`) — the
flagship loop silently tests nothing for that suite. Every future suite rule,
status, or discovery change currently has to be made twice and can diverge
silently. This plan makes `dispatch-swarm.sh` the single owner of discovery +
suite resolution and has `test` consume it through a machine-readable
`--dry-run --porcelain` contract.

**Known overlapping work**: the operator is filing a separate quick-fix bug
bead for the nightly-full mismatch. If, when you start, `_filter_by_suite_tag`
already maps suite names through the config's `tag_filter`, that is the
quick fix having landed — EXPECTED, not drift. This plan then deletes that
interim code as part of Step 2 (the dispatcher becomes the single resolver
either way).

## Current state

- `engine/scripts/dispatch-swarm.sh` — the canonical resolver.
  - Lines 125-136: `CTS_SCENARIOS` env (newline-separated absolute paths)
    takes precedence over ALL suite resolution. Gotcha: any subprocess call
    from Python must explicitly REMOVE `CTS_SCENARIOS` from the environment
    or suite resolution is bypassed.
  - Lines 137-168: suite `all` = recursive enumeration, skipping
    authored-only/cloud-native unless `CTS_INCLUDE_CLOUD_NATIVE=1`.
  - Lines 170-189: regular suites read `.suites."$SUITE".tag_filter` from
    `chart-test-swarm.yaml` and match scenario `.tags` against it.
  - Lines 199-246: the cloud-native authored-only guard filters gke/eks/aks
    scenarios AFTER suite matching (VAL-CLOUD-012).
  - Lines 250-261: `--dry-run` prints and exits BEFORE any run directory or
    cluster work:

    ```bash
    if [ "$_DRY_RUN" -eq 1 ]; then
      echo "==> --dry-run: resolved $COUNT scenario(s):"
      for f in "${MATCHED[@]}"; do
        _sid=$(yq '.id' "$f")
        echo "  $_sid  ($f)"
      done
      echo "==> --dry-run complete; no dispatch performed."
      exit 0
    fi
    ```

- `engine/testgrid/src/chart_test_swarm/commands/test_cmd.py` — the
  divergent copy.
  - Lines 31-44: imports `_find_all_scenarios`, `_resolve_engine_script`,
    `_resolve_project_dir`, `_validate_cluster_name` from `run_cmd`
    (`_find_all_scenarios` is defined at `run_cmd.py:198`).
  - Lines 266-276: suite mode calls `_find_all_scenarios` then
    `_filter_by_suite_tag`.
  - Lines 456-486: `_filter_by_suite_tag` — the divergence:

    ```python
    tags = doc.get("tags", [])
    if isinstance(tags, list) and suite in tags:   # suite NAME as literal tag
        filtered.append(scn_path)
    ```

    plus a best-effort "include on parse failure" branch that the dispatcher
    does not have.
  - Lines 322-328: PASS/FAIL is derived from `run-scenario.sh`'s exit code
    (`rc == 0` → PASS), not from the written result.yaml — SKIP-only
    scenarios count as PASS and a non-zero from an infra hiccup counts as
    scenario FAIL.
- `examples/sample-product-chart/chart-test-swarm.yaml` lines 4-8 — the
  suites table proving the mismatch
  (`nightly-full:     { tag_filter: [nightly] }`).
- `engine/testgrid/src/testgrid/collect.py` — `STATUS_RANK` at lines 28-38;
  per-scenario result docs are parsed by `load_scenario_results` (line 247).
  Reuse this module for status reading rather than re-implementing.
- Test conventions: `engine/testgrid/tests/test_cli_test.py` stubs the whole
  engine via the `CTS_ENGINE_SCRIPTS_DIR` env var (stub scripts under
  `tests/stubs/`); follow that pattern. Plan 001's maintenance note (in
  `plans/001-test-executes-scenarios.md`) is binding: `test` reuses ONE
  shared cluster via `KEEP_CLUSTER=1` — do not change cluster lifecycle here.
- bash >= 4 required; ubuntu-latest CI only; macOS dev runs brew bash. No
  bash-3-isms in the dispatcher change.

## Commands you will need

| Purpose | Command | Expected on success |
|---------|---------|---------------------|
| Python tests | `uv run --directory engine/testgrid pytest -n 2` | all pass |
| Types | `uv run --directory engine/testgrid mypy src/testgrid src/chart_test_swarm` | exit 0 |
| Lint | `uv run --directory engine/testgrid ruff check src/testgrid src/chart_test_swarm` | exit 0 |
| Shell tests | `bats engine/scripts/tests engine/asserts/tests` | all pass |
| Shell lint | `shellcheck engine/scripts/*.sh engine/asserts/*.sh` | exit 0 |
| Porcelain smoke | `bash engine/scripts/dispatch-swarm.sh examples/sample-product-chart nightly-full 1 x --dry-run --porcelain` | one `id<TAB>path` line per nightly scenario, exit 0 |
| Re-sync vendored engine | `engine/skills/chart-test-swarm/scripts/sync-engine.sh && engine/skills/chart-test-swarm/scripts/sync-engine.sh --check` | `==> OK: engine bundle in sync` |

## Scope

**In scope** (the only files you should modify/create):
- `engine/scripts/dispatch-swarm.sh` (add `--porcelain`; nothing else)
- `engine/testgrid/src/chart_test_swarm/commands/test_cmd.py`
- `engine/scripts/tests/` (one new/extended bats file for `--porcelain`)
- `engine/testgrid/tests/test_cli_test.py` (new cases)
- `README.md` (repo root — one short paragraph, Step 4)
- `engine/skills/chart-test-swarm/engine/**` (via sync-engine.sh only)
- `plans/README.md` (status row)

**Out of scope** (do NOT touch):
- `run_cmd.py` — its brief-dispatch mode is intentional (see plan 001's
  maintenance note); `_find_all_scenarios` stays for the `--scenario`/`--all`
  CLI paths.
- Cluster lifecycle in `test_cmd.py` (shared cluster, `KEEP_CLUSTER=1`,
  teardown-in-finally) — the hinge contract from plan 001.
- The fix sub-loop in `test_cmd.py` (lines 330-411) — plan 008's territory.
- Suite semantics themselves (tag_filter format) — WS1 schema v2 (bead 3dn)
  owns evolving the format; this plan only unifies WHO interprets it.

## Git workflow

- Branch: `advisor/006-demote-python-plane`
- Conventional commits (repo style from `git log`, e.g.
  `fix(dispatch): scope --run cleanup to invocation-recorded clusters (7t1, P1)`).
  Suggested: `refactor(test): resolve suites via dispatch-swarm --dry-run --porcelain`
- Do NOT add Claude/AI attribution trailers or session URLs.
- Do NOT push or open a PR — operator handles delivery.
- Any commit touching `engine/` includes the re-synced vendored copy
  (sync-engine.sh) in the same commit.

## Steps

### Step 1: Add `--porcelain` to the dispatcher's dry-run

In `dispatch-swarm.sh`: add `--porcelain` to the flag loop (lines 62-72,
alongside `--dry-run`/`--run`) and to the usage banner (lines 21-32). In the
dry-run block (250-261), when porcelain is set, print ONLY
`printf '%s\t%s\n' "$_sid" "$f"` per scenario — no `==>` decorations, no
extra lines — and exit 0. `--porcelain` without `--dry-run` is an error
(exit 1 with a message). Document in the banner that the output format
(`id<TAB>absolute-path` lines) is a stable machine contract.

Add bats coverage (new `engine/scripts/tests/dispatch-porcelain.bats`, model
on `cloud-authored-dispatch-guards.bats` for fixture/project setup): suite
resolution via tag_filter produces the tab-separated lines; `nightly-full`
resolves the `nightly`-tagged fixture scenario; no run directory is created;
`--porcelain` without `--dry-run` fails.

**Verify**: the porcelain smoke command in the table → tab-separated lines,
exit 0; `bats engine/scripts/tests` → all pass; `shellcheck
engine/scripts/dispatch-swarm.sh` → exit 0.

### Step 2: `test_cmd.py` resolves scenarios through the dispatcher

Add `_resolve_scenarios_via_dispatch(project_dir: Path, suite: str | None) -> list[Path]`:

- resolves `dispatch-swarm.sh` via the existing `_resolve_engine_script`;
- builds env from `os.environ.copy()` then **`env.pop("CTS_SCENARIOS", None)`**
  (dispatch-swarm.sh:125 — CTS_SCENARIOS bypasses suite resolution; a parent
  process that sets it would silently poison discovery);
- runs `["bash", script, str(project_dir), suite or "all", "1", "porcelain", "--dry-run", "--porcelain"]`
  with `capture_output=True`;
- non-zero exit → `_die` with the subprocess stderr (the dispatcher's own
  "no scenarios matched suite" error becomes the user-facing message);
- parses stdout lines on the first tab, returns the paths.

In `run_test_loop` (discovery section, lines 266-283): replace the
`_find_all_scenarios` + `_filter_by_suite_tag` calls with the new function
(both the suite and no-suite branches — the dispatcher handles `all`).
Delete `_filter_by_suite_tag` entirely. If the interim nightly-full quick fix
is present in this function, delete it too — that is the expected overlap.

**Verify**: `grep -n '_filter_by_suite_tag' engine/testgrid/src/chart_test_swarm/commands/test_cmd.py`
→ no output. pytest/mypy/ruff → green (existing tests will need the Step 5
stub before this is fully green — run again after Step 5).

### Step 3: Status from result.yaml, not exit code

After `_run_dispatch_scenario` returns (lines 313-328), locate the scenario's
result: `sorted(reports_dir.glob(f"scenario-{scenario_stem}-*/result.yaml"))[-1]`
(same discovery shape the dispatcher uses at its lines 580-590). Read
`status` with `yaml.safe_load` (import pattern: match `_filter_by_suite_tag`'s
former local import of yaml). Classification:

- `PASS`, `SKIP` → not a failure (SKIP prints its own marker, counts neither
  as passed-with-assertions nor failed; add a `skipped` counter to the
  summary block at lines 444-453);
- `FAIL` or anything else → failure path (fix sub-loop as today);
- file missing → failure path with a distinct message
  (`no result.yaml written`) — this preserves plan 001's anti-regression
  guarantee that a non-executing engine surfaces as failure.

Keep `rc` only as a fallback signal when the file is missing.

**Verify**: pytest (after Step 5 stubs) — the existing
`test_cli_test.py` stubbed-FAIL case still reports 1 failed.

### Step 4: Document the shared-cluster fast lane

- `test_cmd.py` module docstring (lines 1-21): add one line to the loop
  description: shared cluster = speed over isolation; per-scenario fresh
  clusters are the dispatcher's `--run` mode.
- Repo root `README.md`: in the section describing `chart-test-swarm test`
  (search for the `test` command's existing paragraph), add 2-3 sentences:
  `test` runs all scenarios on ONE shared cluster (fast, weaker isolation —
  state can leak between scenarios); `dispatch-swarm.sh <project> <suite> N
  <run-id> --run` is the isolated per-scenario-cluster mode; suite names
  resolve identically in both (single resolver).

**Verify**: `grep -n 'weaker isolation' README.md engine/testgrid/src/chart_test_swarm/commands/test_cmd.py`
→ one hit in each.

### Step 5: Tests

In `engine/testgrid/tests/test_cli_test.py` (follow its
`CTS_ENGINE_SCRIPTS_DIR` stub pattern — read the file's existing stub setup
first):

1. Stub `dispatch-swarm.sh` that records its argv to a file and prints two
   porcelain lines → assert `test` ran exactly those two scenario paths and
   that argv contained `--dry-run` and `--porcelain`.
2. Regression for the mismatch: project fixture whose config maps suite
   `nightly-full` → `tag_filter: [nightly]`, one scenario tagged `nightly`.
   With the real resolution logic stubbed at the dispatch level, assert the
   scenario list is non-empty when `--suite nightly-full` is passed (the stub
   dispatcher can be the real dispatch-swarm.sh here if the fixture project
   is complete — prefer that: it makes this an integration test of the real
   contract).
3. CTS_SCENARIOS poisoning: set `CTS_SCENARIOS` in the parent env, assert
   discovery still resolves via the suite (stub records env).
4. Status-not-exit-code: stub `run-scenario.sh` exits 0 but writes
   `status: FAIL` → summary reports 1 failed. And: exits 1 with
   `status: SKIP` written → summary reports 0 failed, 1 skipped.

**Verify**: `uv run --directory engine/testgrid pytest -n 2` → all pass,
including 4 new cases.

### Step 6: Sync vendored engine, full gates

`engine/skills/chart-test-swarm/scripts/sync-engine.sh` then `--check`;
commit together. Run all gate commands.

## Test plan

Covered in Steps 1 and 5 (bats for the porcelain contract; pytest for
delegation, the nightly-full regression, CTS_SCENARIOS hygiene, and
status-from-file). The nightly-full integration case (Step 5.2) is the
load-bearing one: it fails against the old `_filter_by_suite_tag` by
construction.

## Done criteria

- [ ] All five gates green (pytest incl. 4 new cases, mypy, ruff, bats incl. porcelain suite, shellcheck)
- [ ] `grep -n '_filter_by_suite_tag' engine/testgrid/src/chart_test_swarm/commands/` → no output
- [ ] Porcelain smoke command resolves nightly scenarios for suite `nightly-full`, exit 0
- [ ] `bash engine/scripts/dispatch-swarm.sh examples/sample-product-chart nightly-full 1 x --dry-run` (no porcelain) output unchanged in shape (`==> --dry-run: resolved ...`)
- [ ] `sync-engine.sh --check` → in sync
- [ ] `plans/README.md` status row updated

## STOP conditions

Stop and report back (do not improvise) if:

- `test_cli_test.py`'s existing stub architecture cannot express a dispatch
  stub without rewriting the harness (the stubs are per-script files — if
  you find discovery is NOT routed through `CTS_ENGINE_SCRIPTS_DIR`, report
  rather than bypassing the stub mechanism).
- The dispatcher's dry-run path turns out to have side effects in some branch
  (creates directories, touches reports) — porcelain must be side-effect
  free; report, don't patch around it.
- You need to change how suites are DEFINED in `chart-test-swarm.yaml` —
  that is WS1 (bead 3dn) territory.
- Live-cluster behavior of `test` changes in any way other than which
  scenarios are selected and how status is read.

## Maintenance notes

- `--porcelain` is now a public machine contract; future dispatcher changes
  must keep `id<TAB>path` stable or version it (`--porcelain=v2`).
- WS1 schema v2 (bead 3dn) should treat the dispatcher as the ONLY suite
  interpreter; matrix generation (bead 0he) can consume `--porcelain` too.
- Plan 007 parallelizes the dispatcher's `--run` loop; nothing here conflicts,
  but both plans edit `dispatch-swarm.sh` — coordinate merge order (this one
  is a small, isolated hunk in the dry-run block).
- Reviewer focus: the `env.pop("CTS_SCENARIOS")` line (easy to lose in a
  refactor and the failure is silent), and that SKIP accounting didn't turn
  SKIP into PASS.
