# Plan 008: Stage, gate, then promote — no direct LLM writes into the live chart

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 50d46e85..HEAD -- engine/testgrid/src/chart_test_swarm/commands/fix_cmd.py engine/testgrid/src/chart_test_swarm/commands/test_cmd.py engine/testgrid/src/testgrid/recommendations.py`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Bead:** chart-test-swarm-1vd
- **Priority**: P1
- **Effort**: M
- **Risk**: MED
- **Depends on**: none
- **Category**: security
- **Planned at**: commit `50d46e85`, 2026-07-29

## Why this matters

The fix loop takes raw `$CTS_LLM_CMD` stdout, writes files into the live
chart directory one at a time, and immediately reruns the scenario — no
approval option, no validation between write and execute, and a truncated
LLM response leaves the chart HALF-mutated (files already flushed stay
written). Prior work already fenced the prompt source (bead dij) and
allowlisted the write sink to non-executable chart surfaces (bead 998 /
plan 003). This plan closes the remaining gaps: writes go to a staging copy,
two deterministic gates (`helm lint` + `helm template`, then a rendered-
manifest denylist) run before an ATOMIC promotion, an opt-in
`--require-approval` stops before execution, and the stale comment claiming
an approval gate already exists gets corrected.

## Current state

- `engine/testgrid/src/chart_test_swarm/commands/fix_cmd.py`:
  - `call_llm` (line 142): builds the protocol prompt — `CHANGED FILE:
    <relative-path-from-chart-root>` markers followed by full file content,
    `NO CHANGE` sentinel (prompt text at lines 150-158).
  - `apply_llm_suggestion` (line 215): parses markers and calls
    `_write_chart_file` PER FILE as it goes — the partial-write hazard:

    ```python
    for line in lines:
        if line.startswith("CHANGED FILE: "):
            if current_file is not None and current_lines:
                _write_chart_file(chart_dir, current_file, "\n".join(current_lines) + "\n")
                changes_made = True
    ```

  - `_write_chart_file` (line 258): resolves under `chart_root`, rejects
    escapes (`is_relative_to` check), calls `_validate_chart_write_path`
    (line 279), writes, `os.chmod(target, 0o644)`.
  - `_is_allowed_chart_surface` (line 321): the bead-998 allowlist —
    `.tpl` anywhere, root `Chart.yaml`, root `values*.{yaml,yml,...}`, and
    anything under `templates/`. This surface stays EXACTLY as is.
  - `rerun_scenario` (line 356) and the `fix` entry flow (lines ~795-830):
    `call_llm` → `apply_llm_suggestion(ctx.chart_dir, llm_output)` →
    immediately `rerun_scenario(...)`. No gate, no approval, no atomicity.
- `engine/testgrid/src/chart_test_swarm/commands/test_cmd.py`:
  - `_generate_fix_prompt_text` (lines 203-212): the `test` loop's fix prompt
    is a generic template (no failure evidence in it).
  - Fix sub-loop (lines 348-411): `call_llm` → `apply_llm_suggestion(chart_dir,
    llm_output)` (line 366) → rerun. Same gap, second entry point.
- `engine/testgrid/src/testgrid/recommendations.py`:
  - Lines 39-49: the threat-model comment. Line 47 says the sink `was gated
    by bead 998 (write allowlist + approval in fix_cmd.py)` — the
    **approval half is false**: no approval/confirm mechanism exists anywhere
    in `fix_cmd.py` (verified by grep at the planned-at commit). A
    threat-model comment that overstates the defense is itself a bug; Step 5
    corrects it.
  - `fence_untrusted` (lines 67-89) — the source-side defense; unchanged by
    this plan.
- Conventions: typer CLI (`chart-test-swarm` app in
  `chart_test_swarm/main.py` — follow how existing options like `--no-fix`
  are declared); tests stub the LLM via `CTS_LLM_CMD` and engine scripts via
  `CTS_ENGINE_SCRIPTS_DIR` (see `engine/testgrid/tests/test_cli_test.py`
  and the fix-loop tests from plan 003 in `engine/testgrid/tests/` — grep
  `apply_llm_suggestion` there first). `helm` and `rsync` are available on
  dev boxes and in CI images. Vendored engine copy synced via sync-engine.sh.

## Commands you will need

| Purpose | Command | Expected on success |
|---------|---------|---------------------|
| Python tests | `uv run --directory engine/testgrid pytest -n 2` | all pass |
| Types | `uv run --directory engine/testgrid mypy src/testgrid src/chart_test_swarm` | exit 0 |
| Lint | `uv run --directory engine/testgrid ruff check src/testgrid src/chart_test_swarm` | exit 0 |
| Shell canary | `bats engine/scripts/tests engine/asserts/tests` | all pass (no shell changes expected) |
| Gate sanity | `helm lint examples/sample-product-chart/chart && helm template examples/sample-product-chart/chart >/dev/null` | exit 0 |
| Re-sync vendored engine | `engine/skills/chart-test-swarm/scripts/sync-engine.sh && ... --check` | in sync |

## Scope

**In scope** (the only files you should modify/create):
- `engine/testgrid/src/chart_test_swarm/commands/fix_cmd.py`
- `engine/testgrid/src/chart_test_swarm/commands/test_cmd.py` (routing only)
- `engine/testgrid/src/chart_test_swarm/main.py` (the `--require-approval`
  option declaration, if options live there — follow where `--no-fix` is
  declared)
- `engine/testgrid/src/testgrid/recommendations.py` (comment fix only)
- `engine/testgrid/tests/` (new/extended fix-loop tests)
- `engine/skills/chart-test-swarm/engine/**` (via sync-engine.sh only)
- `plans/README.md` (status row)

**Out of scope** (do NOT touch):
- `_is_allowed_chart_surface` / `_validate_chart_write_path` semantics — the
  bead-998 allowlist is settled; staging reuses it unchanged.
- `fence_untrusted` and prompt construction in `recommendations.py` (bead dij
  territory) — only the stale comment changes.
- The `CHANGED FILE:` protocol itself — replacing it with a structured
  format is a separate future discussion; this plan hardens around it.
- Engine shell scripts.

## Git workflow

- Branch: `advisor/008-fix-loop-staged-apply`
- Conventional commits, repo style (e.g.
  `fix(security): fence untrusted detail in the LLM fix prompt (dij, P1)`).
  Suggested: `fix(security): stage+gate LLM chart writes; atomic promotion; --require-approval`
- No Claude/AI attribution trailers or session URLs.
- Do NOT push or open a PR — operator handles delivery.
- Engine-touching commits include the re-synced vendored copy.

## Steps

### Step 1: `stage_llm_suggestion` — parse into a copy, never the live chart

In `fix_cmd.py`, add:

```python
def stage_llm_suggestion(chart_dir: Path, llm_output: str, stage_root: Path) -> tuple[Path, str]:
    """Copy the chart into stage_root/chart, apply the LLM output THERE.

    Returns (staged_chart_dir, diff). The live chart_dir is never written.
    """
```

- `shutil.copytree(chart_dir, staged, dirs_exist_ok=False)`;
- run the existing marker-parse loop against `staged` (reuse
  `_write_chart_file` — its traversal guard and `_validate_chart_write_path`
  allowlist apply to the stage exactly as they did to the live dir);
- compute the diff between `chart_dir` and `staged`
  (`difflib.unified_diff` per changed file, or shell out to
  `diff -ru` — pick one, deterministic output);
- stage location contract: `reports_dir/<rec-or-run-id>/fix-stage/attempt-N/`
  — attempt number supplied by the caller.

Refactor `apply_llm_suggestion` to be a thin composition used by existing
callers until Steps 3-4 rewire them: stage → gates (Step 2) → promote
(Step 3). Keep its public signature `(chart_dir, llm_output) -> str`
returning the diff, so plan-003-era tests keep compiling; they will now
exercise the staged path.

**Verify**: `uv run --directory engine/testgrid pytest -n 2 -k fix` → existing
fix tests pass (they now run through staging).

### Step 2: Deterministic gates on the staged chart

Add `def gate_staged_chart(staged: Path, baseline: Path) -> list[str]`
returning a list of violations (empty = pass):

1. `helm lint <staged>` — non-zero → violation with helm's stderr tail.
2. `helm template <staged>` (NO `--validate` — offline render, no cluster) —
   non-zero → violation; capture rendered stdout.
3. Denylist on NEW constructs: render `baseline` the same way; parse both
   renders with `yaml.safe_load_all`; flag a violation for each denylisted
   construct present in the staged render but absent from the baseline
   render:
   - `spec.**.hostPath` volumes
   - `hostNetwork: true`, `hostPID: true`, `hostIPC: true`
   - `securityContext.privileged: true`
   - `ClusterRoleBinding`/`RoleBinding` whose `roleRef.name == "cluster-admin"`
   Compare as sets of (kind, name, construct) tuples so a construct the chart
   ALREADY had does not block a fix.
   If the BASELINE render itself fails (chart already broken — common when
   the fix targets a template error), skip the comparison and require only
   gates 1-2 on the staged chart; record `baseline render failed;
   denylist comparison skipped` in the returned notes.

Gate subprocess calls must be injectable for tests (module-level
`_run_helm = subprocess.run` seam, or pass a runner — match how existing
tests stub subprocess if a pattern exists; check first).

**Verify**: new unit tests (Step 6) for each denylist construct; plus the
gate sanity command from the table against the sample chart → exit 0.

### Step 3: Atomic promotion

`def promote_staged_chart(staged: Path, chart_dir: Path) -> None`: run
`rsync -a --delete --exclude .git <staged>/ <chart_dir>/` via subprocess
(rsync is the engine's established sync tool — same choice as
sync-engine.sh). On rsync absence (`FileNotFoundError`), raise with a clear
message rather than falling back to a non-atomic copy loop. Promotion happens
ONLY when `gate_staged_chart` returned no violations. On violations: leave
the stage in place (it is evidence), write the violations into the attempt's
history entry (`append_history_entry` already exists — reuse it), and return
the "not applied" outcome to the caller so the rerun is SKIPPED for that
attempt.

**Verify**: unit test — gated-out suggestion leaves `chart_dir` bytes
identical (hash the tree before/after) and no rerun invoked (stub records).

### Step 4: `--require-approval` and rewiring both entry points

- Add `--require-approval` (default off; also honored via env
  `CTS_FIX_REQUIRE_APPROVAL=1`) to the `fix` command's options, following the
  declaration style of the existing options. Behavior: stage + gates run;
  then STOP before promotion with exit code 30, printing the stage path and
  diff location (`fix-stage/attempt-N/`), so an operator can inspect and
  re-run without the flag to proceed. Autonomous default stays on because the
  execution target is an ephemeral kind cluster — state that rationale in
  the option's help text.
- `fix` flow (lines ~795-830): replace the direct
  `apply_llm_suggestion` + `rerun_scenario` sequence with
  stage → gate → (approval stop | promote) → rerun.
- `test_cmd.py` fix sub-loop (the `apply_llm_suggestion` call at line 366):
  route through the same composed function — one code path for both entry
  points. `test` does not grow an approval flag in this plan (its loop is
  the autonomous lane); note that in the docstring.

**Verify**: `uv run --directory engine/testgrid pytest -n 2` all pass; a CLI
smoke with a stub LLM (`CTS_LLM_CMD` printing a benign values change) and
`--require-approval` exits 30 with the chart untouched.

### Step 5: Correct the stale threat-model comment

`recommendations.py` line 47: rewrite the parenthetical so it matches
reality, e.g. `... whose SINK is gated by bead 998 (non-executable write
allowlist in fix_cmd.py) plus plan 008 (staged apply, helm lint/template +
denylist gates, atomic promotion, optional --require-approval)`. Comments
describing security posture must not overclaim.

**Verify**: `grep -n 'allowlist + approval' engine/testgrid/src/testgrid/recommendations.py`
→ no output.

### Step 6: Tests

Extend the plan-003-era fix tests (find them:
`grep -rln 'apply_llm_suggestion\|_write_chart_file' engine/testgrid/tests/`)
and add:

1. **Truncation atomicity** (the load-bearing case): LLM output declaring two
   `CHANGED FILE:` blocks, second content truncated mid-file → after the
   call, the LIVE chart contains either both complete files (if gates pass)
   or NEITHER — never file one only. This fails against the old streaming
   writer by construction.
2. Denylist: fix output introducing `hostPath` → violation, chart untouched,
   history entry records the violation.
3. Baseline-broken chart: baseline render fails → gates 1-2 only, promotion
   still possible.
4. `--require-approval`: exit 30, stage exists, chart untouched, no rerun.
5. Allowlist unchanged: writing `chart-test/asserts/evil.sh` still rejected
   (regression guard for bead 998 — the staged root must enforce the same
   `_validate_chart_write_path`).
6. `test_cmd` routing: the `test` fix sub-loop goes through the staged path
   (stub records which function ran).

**Verify**: `uv run --directory engine/testgrid pytest -n 2` → all pass incl.
the 6 new cases; mypy + ruff exit 0.

### Step 7: Sync vendored engine, full gates

sync-engine.sh + `--check`; commit together; run every command in the table.

## Test plan

Step 6 is the test plan; case 1 (truncation atomicity) and case 5 (allowlist
regression) are the ones a reviewer should read first. Model test structure
on the existing fix-loop tests from plan 003.

## Done criteria

- [ ] pytest exits 0 incl. the 6 new cases; mypy + ruff exit 0
- [ ] `grep -n 'allowlist + approval' engine/testgrid/src/testgrid/recommendations.py` → no output
- [ ] `grep -n 'def stage_llm_suggestion\|def gate_staged_chart\|def promote_staged_chart' engine/testgrid/src/chart_test_swarm/commands/fix_cmd.py` → three hits
- [ ] No direct-write path remains: every `_write_chart_file` call site
      receives a STAGED root, never `ctx.chart_dir` /
      `resolved_project / "chart"` directly (inspect call sites)
- [ ] `bats engine/scripts/tests engine/asserts/tests` still green (no shell drift)
- [ ] `sync-engine.sh --check` → in sync
- [ ] `plans/README.md` status row updated

## STOP conditions

Stop and report back (do not improvise) if:

- The plan-003 tests assert direct-write behavior so specifically that
  staging breaks their INTENT (not just their mechanics) — reconcile with the
  plan file `plans/003-gate-llm-fix-loop.md` before editing any test.
- `helm` is not stubbed/stubable in the pytest environment and gate tests
  would need a real helm binary in unit scope — check how CI runs pytest
  (no helm in the pytest job) and keep gate subprocess calls injectable; if
  that seam can't be built cleanly, report.
- You are tempted to weaken `_is_allowed_chart_surface` to "make a fix
  apply" — hard no; that is the settled bead-998 boundary.
- The denylist grows beyond the five listed constructs during implementation
  — scope creep; ship the five, file a follow-up bead for more.
- rsync is unavailable in some execution environment you need to support —
  report; do not silently fall back to non-atomic copying.

## Maintenance notes

- The denylist is a DENYLIST — necessarily incomplete. It raises the bar; it
  does not close the boundary. Future additions (e.g. `hostPort`,
  `NodePort` introduction, image registry changes) belong in follow-up beads;
  keep the honest labeling in the code comment.
- If/when the `CHANGED FILE:` protocol is replaced with a structured format
  (JSON manifest of files), `stage_llm_suggestion` is the only parser to
  change — the gate/promote pipeline is format-agnostic.
- Reviewer focus: promotion only on empty violations; exit-code 30 contract;
  the baseline-render-failed branch (it must not become a bypass — gates 1-2
  still bind); recommendations.py comment accuracy.
- Interaction with plan 006: it touches `test_cmd.py` discovery, this plan
  touches its fix sub-loop — disjoint hunks, either merge order works.
