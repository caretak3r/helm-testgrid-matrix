# Plan 005: Make result.yaml mechanically written — one writer, atomic, always parseable

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 50d46e85..HEAD -- engine/scripts/run-scenario.sh engine/scripts/dispatch-swarm.sh engine/scripts/lib/output-contract.sh engine/testgrid/src/testgrid/collect.py`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Bead:** chart-test-swarm-p0t
- **Priority**: P1
- **Effort**: M
- **Risk**: MED
- **Depends on**: none
- **Category**: tech-debt
- **Planned at**: commit `50d46e85`, 2026-07-29

## Why this matters

The project's core promise is artifact-backed evidence, yet every
`result.yaml` is hand-assembled with `echo`/`printf` and shell interpolation.
Multiline assert notes have already broken YAML parsing badly enough that the
dispatcher extracts status with `grep` instead of yq (VAL-ENGINE-034), and the
Python collector carries a whole recovery path that reconstructs status from
the aggregate file when a per-scenario file is malformed. Two independent
status vocabularies exist (shell and Python). This plan makes the writer
mechanical — yq-mediated, atomic tmp+mv writes, one validated vocabulary, a
JSON schema gate — so the recovery heuristics can be retired and so plan 007
(parallel workers) has safe concurrent reads to build on.

## Current state

- `engine/scripts/run-scenario.sh` — per-scenario writer.
  - Lines 538-546: result.yaml is started incrementally ("Start result.yaml as
    we go so a crashed run still leaves breadcrumbs") via an `echo` block
    redirected `> "$RESULT"`.
  - Lines 548-560: `emit_assert()` appends per-assert YAML by hand:

    ```bash
    emit_assert() {
      # $1=type $2=status $3=notes [$4=depth_level] [$5=detail]
      local t="$1" s="$2" n="$3"
      ...
        echo "  - type: $t"
        echo "    status: $s"
        [ -n "$depth" ] && echo "    depth_level: $depth"
        [ -n "$detail" ] && echo "    detail: $detail"
        printf '    notes: |\n'
        printf '      %s\n' "${n//$'\n'/$'\n      '}"
      } >> "$RESULT"
    ```

    The `notes` block-scalar re-indentation is what breaks: notes containing
    inconsistent indentation/control sequences have produced unparsable files.
  - Lines 974-979: final wrap appends `status: $overall`, `finished_at:`,
    `log_dir:` with plain `echo >>`.
- `engine/scripts/dispatch-swarm.sh` — run-level writer + reader.
  - Lines 529-546: `_write_run_result_yaml()` regenerates the run-level
    `result.yaml` after every scenario via an `echo` block redirected
    `> "$RUN_DIR/result.yaml"` — a non-atomic in-place truncate+write; the
    dashboard's `--watch` polls this exact file mid-run.
  - Lines 584-590: per-scenario status is read with grep, with the comment:
    `# Use grep for status extraction — some result.yaml have multi-line
    notes that confuse yq's YAML parser (VAL-ENGINE-034)`.
  - Lines 598-603: a `case` statement encodes the shell-side status
    vocabulary: `PASS`, `FAIL`, `SKIP|INTERRUPTED`, `*`.
- `engine/scripts/lib/output-contract.sh` — lines 99-102: assert detail is
  captured with the comment `Capture detail (opaque — stored as-is; no JSON
  validation)` and later embedded into result.yaml unvalidated.
- `engine/testgrid/src/testgrid/collect.py` — the reader.
  - Lines 28-45: `STATUS_RANK` (FAIL/PARTIAL/UNTESTED/INCONCLUSIVE/
    INTERRUPTED/SKIP/AUTHORED/PASS) and `KNOWN_STATUSES` (adds UNKNOWN) — the
    Python-side vocabulary, independent of the shell `case`.
  - Line 247 on: `load_scenario_results()` implements the recovery path —
    when a per-scenario result.yaml fails to parse it reconstructs a minimal
    record from the aggregate file
    (`fail_msg="result.yaml had parse errors; status from aggregate"`, line 298).
- Conventions that apply:
  - bash >= 4 required (VAL-ENGINE-039 preflight in dispatch-swarm.sh:74-80);
    macOS dev boxes run brew bash from `/opt/homebrew` — do not introduce
    bash-3-isms, and do not rely on GNU-only flags (BSD/GNU divergence is a
    known issue here; see the awk-not-envsubst comment at
    dispatch-swarm.sh:400-404).
  - yq v4 (mikefarah) is a hard engine dependency (`command -v yq` guard at
    dispatch-swarm.sh:91). `yq -i` already does its own tmp+replace; still
    wrap multi-step edits in explicit tmp+`mv -f` where a partial sequence
    could be observed.
  - `check-jsonschema` is already a dependency (`engine/testgrid/pyproject.toml`
    dependencies) and installed in CI for the bats job.
  - The vendored-copy convention: `engine/skills/chart-test-swarm/engine/` is
    a copy maintained by `engine/skills/chart-test-swarm/scripts/sync-engine.sh`;
    CI's `bundle-drift` job fails if you change engine/ without re-syncing.

## Commands you will need

| Purpose | Command | Expected on success |
|---------|---------|---------------------|
| Python tests | `uv run --directory engine/testgrid pytest -n 2` | all pass |
| Types | `uv run --directory engine/testgrid mypy src/testgrid src/chart_test_swarm` | exit 0 |
| Lint | `uv run --directory engine/testgrid ruff check src/testgrid src/chart_test_swarm` | exit 0 |
| Shell tests | `bats engine/scripts/tests engine/asserts/tests` | all pass |
| Shell lint | `shellcheck engine/scripts/*.sh engine/scripts/lib/*.sh engine/asserts/*.sh` | exit 0 |
| Schema check | `check-jsonschema --schemafile engine/templates/result.schema.json <file>` | exit 0 (after Step 4) |
| Re-sync vendored engine | `engine/skills/chart-test-swarm/scripts/sync-engine.sh && engine/skills/chart-test-swarm/scripts/sync-engine.sh --check` | `==> OK: engine bundle in sync` |

## Scope

**In scope** (the only files you should modify/create):
- `engine/scripts/lib/result-emit.sh` (create)
- `engine/scripts/tests/result-emit.bats` (create)
- `engine/scripts/run-scenario.sh` (switch writes to the lib)
- `engine/scripts/dispatch-swarm.sh` (switch writes + status read)
- `engine/templates/result.schema.json` (create)
- `engine/testgrid/src/testgrid/collect.py` (warning counter only)
- `engine/testgrid/tests/` (one new test file for vocabulary drift + golden compat)
- `engine/skills/chart-test-swarm/engine/**` (via sync-engine.sh only — never edit by hand)
- `plans/README.md` (status row)

**Out of scope** (do NOT touch):
- Removing the collector's recovery path — explicitly deferred (see
  Maintenance notes); this plan only instruments it.
- `engine/scripts/lib/output-contract.sh` semantic changes — detail JSON
  validation belongs to plan 009, not here.
- `engine/testgrid/src/testgrid/build.py` / dashboard templates — the
  dashboard consumes the same parsed shapes; if it needs changes, STOP.

## Git workflow

- Branch: `advisor/005-result-yaml-mechanical-writer`
- Conventional commits, one per step, matching repo style from `git log`
  (e.g. `fix(dispatch): scope --run cleanup to invocation-recorded clusters (7t1, P1)`).
  Suggested: `refactor(engine): route result.yaml through result-emit.sh (atomic, yq-backed)`
- Do NOT add any Claude/AI attribution trailers or session URLs.
- Do NOT push or open a PR — the operator handles delivery.
- Every commit that touches `engine/` must include the re-synced
  `engine/skills/chart-test-swarm/engine/` copy in the SAME commit
  (run sync-engine.sh before committing), or CI's bundle-drift job fails.

## Steps

### Step 1: Write `result-emit.sh` + its bats suite (tests first)

Create `engine/scripts/lib/result-emit.sh`, sourceable with no side effects at
parse time (match the convention documented at the top of
`engine/asserts/lib/assert-helpers.sh`). Functions, all writing via yq with
values passed through `strenv()` env injection — never string interpolation
into the YAML expression:

- `result_init <file> <scenario_id> <scenario_path> <project_dir> <provider>`
  — creates the file with `started_at` and an empty `asserts: []`.
- `result_emit_assert <file> <type> <status> <notes> [depth] [detail]` —
  appends one entry to `.asserts`; `notes` may be arbitrary multiline text.
- `result_finalize <file> <status> <log_dir>` — sets `status`, `finished_at`,
  `log_dir`.
- `result_write_run_summary <file> <run_id> <suite> <total> <pass> <fail> <skip> <scenario_lines>`
  — run-level summary; `scenario_lines` is newline-separated `id=status`
  pairs (same shape `_SCENARIO_RESULTS` uses today).
- Every function validates `<status>` against one list defined at the top of
  the file: `PASS FAIL SKIP INTERRUPTED PARTIAL UNTESTED INCONCLUSIVE AUTHORED`
  (must mirror `collect.py` `STATUS_RANK`, lines 28-38) and exits non-zero on
  anything else.
- Atomicity: build the new content in `"$file.tmp.$$"` and `mv -f` onto the
  target. `mv` within one directory is atomic on the same filesystem; the tmp
  file must live next to the target, not in `/tmp`.

Create `engine/scripts/tests/result-emit.bats` (model structure on
`engine/scripts/tests/artifact-contract.bats`). Cases, minimum:

1. notes containing `: `, `|`, `#`, quotes, tabs, and inconsistent leading
   whitespace → file parses with `yq '.'` after every call.
2. notes containing an embedded line that looks like YAML
   (`status: PASS\n  - type: fake`) → parses, and `yq '.status'` still
   returns the real top-level value.
3. invalid status (`result_finalize f BOGUS ...`) → non-zero exit, file
   unchanged.
4. atomicity: after any sequence of calls, no `*.tmp.*` file remains and the
   target always parses (loop the sequence, `yq '.' ` after each call).
5. run summary output round-trips: `yq '.scenarios[0].id'` / `.status` match
   the inputs.

**Verify**: `bats engine/scripts/tests/result-emit.bats` → all pass.
`shellcheck engine/scripts/lib/result-emit.sh` → exit 0.

### Step 2: Switch `run-scenario.sh` to the lib

- Source the lib next to the existing `output-contract.sh` source line
  (search: `. "$SCRIPT_DIR/lib/output-contract.sh"`).
- Replace the init block at lines 538-546 with `result_init`.
- Replace the body of `emit_assert()` (548-560) with a call to
  `result_emit_assert` — keep the `emit_assert` name and 5-arg signature so
  its ~15 call sites in this file don't change.
- Replace the final wrap (974-979) with `result_finalize`.
- Keep the crash-breadcrumb property: `result_init` runs at the same early
  point the current init block does.

**Verify**: `bats engine/scripts/tests` → all pass (several suites replay
scenario artifacts; they now see yq-normalized files — if any fail on
formatting expectations, fix the TEST expectation only when the test asserted
byte formatting rather than parsed values; otherwise STOP).
`shellcheck engine/scripts/run-scenario.sh` → exit 0.

### Step 3: Switch `dispatch-swarm.sh` writes and reads

- Replace `_write_run_result_yaml()` (529-546) internals with
  `result_write_run_summary` (source the lib near the top, after
  `lib/prefix-check.sh` at line 100).
- Replace the grep status extraction (584-590) with
  `yq '.status // ""' "$_scen_result_dir/result.yaml"` — safe now that Step 2
  guarantees parseability. Keep the empty→FAIL fallback exactly as-is.
- Do NOT touch the `case` classification (598-603) beyond what the vocabulary
  test in Step 5 requires.

**Verify**: `bats engine/scripts/tests` → all pass;
`shellcheck engine/scripts/dispatch-swarm.sh` → exit 0.

### Step 4: Add `engine/templates/result.schema.json` + wire it into bats

Write a JSON schema for the per-scenario result.yaml: required
`scenario_id`, `status` (enum = the vocabulary), `started_at`; optional
`finished_at`, `log_dir`, `asserts[]` with `type`/`status`/`notes` and
optional `depth_level`/`detail`. Mirror the field names exactly as
`collect.py:_scenario_from_result` reads them (open collect.py and match —
do not invent fields). Add a bats case to `result-emit.bats` that validates a
lib-produced file: `check-jsonschema --schemafile engine/templates/result.schema.json <file>`.

**Verify**: the new bats case passes.

### Step 5: Vocabulary drift test + recovery-path instrumentation (Python)

- New `engine/testgrid/tests/test_status_vocab_drift.py`:
  - reads the status list line from `engine/scripts/lib/result-emit.sh`
    (anchor it with a greppable marker comment, e.g.
    `# STATUS-VOCAB: PASS FAIL ...` so the test parses one line);
  - asserts set-equality with `collect.STATUS_RANK.keys()`;
  - asserts every status named in dispatch-swarm.sh's `case` arms (grep
    `^      PASS)\|FAIL)\|SKIP|INTERRUPTED)` region) is in the vocabulary.
- In `collect.py:load_scenario_results`, in the `yaml.YAMLError` recovery
  branch, add a single stderr warning
  (`warn: result-recovery fallback used for <path>` — the print pattern at
  the existing `warn: skipping malformed` message is the exemplar) so future
  runs can prove the heuristics have gone quiet before removal.

**Verify**: `uv run --directory engine/testgrid pytest -n 2` → all pass,
including the new drift test. mypy + ruff → exit 0.

### Step 6: Sync the vendored engine and run everything

Run `engine/skills/chart-test-swarm/scripts/sync-engine.sh`, then `--check`.
Commit canonical + vendored copy together.

**Verify**: all five gate commands in the table above → green;
`sync-engine.sh --check` → `==> OK: engine bundle in sync`.

## Test plan

- New: `engine/scripts/tests/result-emit.bats` (cases listed in Step 1 + the
  schema case from Step 4). This is the load-bearing deliverable: case 1/2
  fail against the old `emit_assert` by construction (hand-built block
  scalars), pass against the lib.
- New: `engine/testgrid/tests/test_status_vocab_drift.py` (Step 5).
- Golden compatibility: `engine/testgrid/tests/` already contains collector
  tests (e.g. `test_collect_skip.py`) with fixture result.yaml files — run
  them unmodified; they must still pass, proving readers are format-tolerant
  to yq normalization.
- Existing bats replay suites (`artifact-bundle-replay.bats`,
  `apply-scenario-product-replay.bats`) act as end-to-end regression.

## Done criteria

- [ ] `bats engine/scripts/tests engine/asserts/tests` exits 0, incl. `result-emit.bats`
- [ ] `uv run --directory engine/testgrid pytest -n 2` exits 0, incl. the drift test
- [ ] mypy + ruff commands exit 0
- [ ] `shellcheck engine/scripts/*.sh engine/scripts/lib/*.sh engine/asserts/*.sh` exits 0
- [ ] `grep -n 'Use grep for status extraction' engine/scripts/dispatch-swarm.sh` → no output (workaround removed)
- [ ] `grep -c 'echo "  - type:' engine/scripts/run-scenario.sh` → 0 (hand-built assert YAML gone)
- [ ] `engine/skills/chart-test-swarm/scripts/sync-engine.sh --check` → in sync
- [ ] `plans/README.md` status row updated

## STOP conditions

Stop and report back (do not improvise) if:

- Any consumer-facing byte-format change breaks the collector's existing
  fixture/golden tests — do not edit those tests to match; the format
  normalization was supposed to be read-compatible.
- A bats replay suite fails for a reason other than byte-format assertions
  (i.e. parsed VALUES differ) — that means the lib changed semantics, not
  just formatting.
- `yq --version` on the machine is not v4.x (the lib's expressions assume
  mikefarah yq v4, same as the rest of the engine).
- The dashboard build (`engine/testgrid` build/template code) turns out to
  read result.yaml bytes directly rather than via `collect.py` — dashboard
  changes are out of scope.
- The atomicity bats case is flaky — do not add sleeps/retries; report.

## Maintenance notes

- Follow-up (file a bead at close): after one release with the Step 5 warning
  silent in real runs, delete the recovery path in
  `collect.py:load_scenario_results` and its aggregate-fallback plumbing.
- Plan 007 builds directly on this: parallel workers require the atomic
  run-level summary writes introduced here. Plan 009 adds detail JSON
  validation on top of the same files.
- Reviewer focus: `strenv()` usage everywhere (no value ever interpolated
  into a yq expression string), tmp files co-located with targets, and the
  vocabulary marker comment staying greppable.
