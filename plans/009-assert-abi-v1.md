# Plan 009: Freeze the assert ABI — normative v1 doc, conformance harness, validated detail

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 50d46e85..HEAD -- engine/scripts/lib/output-contract.sh engine/asserts engine/scripts/check-custom-assertions.sh`
> Plan 005 may have landed (result-emit.sh changes near output-contract.sh
> call sites) — that is expected. Anything else: compare the "Current state"
> excerpts before proceeding; on a mismatch, STOP.

## Status

- **Bead:** chart-test-swarm-rs7
- **Priority**: P2
- **Effort**: M
- **Risk**: MED (wide mechanical migration across ~30 assert scripts)
- **Depends on**: none (scheduling: land BEFORE or WITH the WS6 pluggable
  packs epic, bead 3g7 — packs multiply the consumer surface this ABI
  governs; freezing v1 after packs ship would mean freezing whatever
  accidentally happened)
- **Category**: tech-debt
- **Planned at**: commit `50d46e85`, 2026-07-29

## Why it matters

Consumer extensibility rides on an implicit contract: executable filename,
exported env vars, two positional args, free-form `ASSERTION_RESULT` stdout
markers, and a self-declared depth label. None of it is written down
normatively, `ASSERTION_DETAIL` is embedded into result.yaml with zero
validation ("opaque — stored as-is"), and every assert hand-rolls its own yq
field parsing. The framework cannot PROVE an L3 assert exercises behavior —
that is irreducible — but it can freeze the ABI so packs (WS6) and consumer
asserts have a stable target, validate the machine-readable parts, and give
assert authors typed accessors so the de-facto request model converges
without breaking the exec ABI.

## Current state

- `engine/scripts/run-scenario.sh` — the invoker:
  - Line 195: `export KUBE_CONTEXT` (plus `HELM_KUBECONTEXT`, line 196).
  - Lines 935-944: per-assert invocation contract:

    ```bash
    # Export everything an assert might need (VAL-PLUGGABLE-007).
    export RELEASE="$PRODUCT_RELEASE"
    export NAMESPACE="$PRODUCT_NS"
    export PROJECT_DIR
    export ASSERT_INDEX="$i"
    export SCENARIO
    ...
    PROJECT_DIR="$PROJECT_DIR" bash "$resolved" "$SCENARIO" "$i" > "$alog" 2>&1
    ```

    Exit-code contract preserved as VAL-PLUGGABLE-008: 0 → PASS, non-zero →
    FAIL, unless overridden by a structured line.
- `engine/scripts/lib/output-contract.sh`:
  - `lookup_depth()` (line 21) — registry-based depth resolution.
  - `parse_assert_log()` (line 61) — scans for the LAST
    `ASSERTION_RESULT: PASS|FAIL|SKIP` and `ASSERTION_DETAIL: <json>` lines,
    anchored prefixes, exit-code fallback on absence/malformation.
  - Lines 99-102 — the validation gap this plan closes:

    ```bash
    # ── Capture detail (opaque — stored as-is; no JSON validation) ────
    if [ -n "$last_detail_line" ]; then
      _PARSED_DETAIL=$(echo "$last_detail_line" | sed 's/^[[:space:]]*ASSERTION_DETAIL:[[:space:]]*//')
    ```

  - `resolve_assert_script()` (line 124) — consumer-first resolution:
    `$PROJECT_DIR/chart-test/asserts/<type>.sh` if executable, else engine
    assert, else FAIL. Documented as "the single source of truth" — this
    plan does NOT change resolution.
- `engine/asserts/registry.yaml` — depth registry; header defines the
  L0-L3 taxonomy (L0 render-only … L3 behavioral/traffic/enforcement).
- `engine/scripts/check-custom-assertions.sh` (lines 79-150) — the linter:
  executable bit, `# DEPTH:` header, valid L0-L3 value, registry membership,
  header↔registry agreement. Syntactic only, by design.
- `engine/asserts/*.sh` — ~30 engine asserts; each self-parses scenario
  fields, e.g. `engine/asserts/pods-ready.sh` lines 14-19:

  ```bash
  SCENARIO="$1"; IDX="$2"
  NS=$(yq      ".asserts[$IDX].namespace" "$SCENARIO")
  SEL=$(yq     ".asserts[$IDX].selector // \"\"" "$SCENARIO")
  TIMEOUT=$(yq ".asserts[$IDX].timeout  // \"5m\"" "$SCENARIO")
  ```

- `engine/asserts/lib/assert-helpers.sh` — the existing shared helper
  library (`wait_with_backoff`, `selector_for_release`, `parse_http_code`).
  Its header documents the convention: sourceable with NO side effects at
  parse time. New accessors go here.
- Conventions: bash >= 4; no bash-3-isms; BSD/GNU awk-safe patterns; jq and
  yq v4 are hard dependencies; bats suites live in `engine/scripts/tests`
  and `engine/asserts/tests` (per-assert suites like `mesh-mtls-enforced.bats`
  are the structural exemplars). Vendored copy synced via sync-engine.sh.

## Commands you will need

| Purpose | Command | Expected on success |
|---------|---------|---------------------|
| Shell tests | `bats engine/scripts/tests engine/asserts/tests` | all pass |
| Shell lint | `shellcheck engine/scripts/*.sh engine/scripts/lib/*.sh engine/asserts/*.sh engine/asserts/lib/*.sh` | exit 0 |
| Python canary | `uv run --directory engine/testgrid pytest -n 2` | all pass |
| Conformance (after Step 4) | `bash engine/scripts/assert-conformance.sh engine/asserts/pods-ready.sh` | `CONFORMS` + exit 0 |
| Re-sync vendored engine | `engine/skills/chart-test-swarm/scripts/sync-engine.sh && ... --check` | in sync |

## Scope

**In scope** (the only files you should modify/create):
- `docs/assert-abi-v1.md` (create)
- `engine/scripts/lib/output-contract.sh` (detail JSON validation)
- `engine/asserts/lib/assert-helpers.sh` (accessors)
- `engine/asserts/*.sh` (mechanical accessor migration, batched)
- `engine/scripts/assert-conformance.sh` (create)
- `engine/scripts/tests/` + `engine/asserts/tests/` (new/extended bats)
- `engine/skills/chart-test-swarm/engine/**` (via sync-engine.sh only)
- `plans/README.md` (status row)

**Out of scope** (do NOT touch):
- `resolve_assert_script()` — resolution semantics are settled.
- `engine/templates/scenario.schema.json` — the assertion `oneOf` refactor
  belongs to WS1 schema v2 (bead 3dn).
- The exec ABI itself (argv, env names, exit codes) — v1 FREEZES what
  exists; it changes nothing consumers already rely on.
- `check-custom-assertions.sh` beyond pointing its error messages at the new
  doc (one-line changes only).

## Git workflow

- Branch: `advisor/009-assert-abi-v1`
- Conventional commits per step batch (repo style from `git log`).
  Suggested: `docs(abi): normative assert ABI v1` /
  `feat(asserts): typed scenario accessors + detail JSON validation` /
  `refactor(asserts): migrate engine asserts to accessors (batch N)`
- No Claude/AI attribution trailers or session URLs.
- Do NOT push or open a PR — operator handles delivery.
- Engine-touching commits include the re-synced vendored copy.

## Steps

### Step 1: Write `docs/assert-abi-v1.md`

Normative, versioned, written for a consumer author who has never read the
engine. Sections (inline the facts from "Current state" — verify each against
the live code as you write):

1. **Invocation**: argv = `<scenario-yaml-path> <assert-index>`; runner is
   `bash <script>`; cwd unspecified (scripts must not assume it).
2. **Environment**: `RELEASE`, `NAMESPACE`, `PROJECT_DIR`, `ASSERT_INDEX`,
   `SCENARIO`, `KUBE_CONTEXT`, `HELM_KUBECONTEXT` — semantics of each, and
   the rule: kubectl/helm calls SHOULD use `--context "$KUBE_CONTEXT"` /
   `--kube-context`; bare calls work only because the runner pins the
   current context (and plan 007's private-kubeconfig mode makes bare calls
   safe under parallelism — mention it if 007 has landed).
3. **Output contract**: `ASSERTION_RESULT: PASS|FAIL|SKIP` (last wins,
   line-anchored), `ASSERTION_DETAIL: <single-line JSON object>` (as of this
   plan: MUST be valid JSON or it is dropped with a note), exit-code
   fallback (0 → PASS, non-zero → FAIL).
4. **Resolution & layering**: consumer `chart-test/asserts/<type>.sh` wins if
   executable; engine fallback; the non-executable-consumer failure mode.
5. **Depth**: `# DEPTH: L0-L3` header + registry membership + agreement
   (enforced by `check-custom-assertions.sh`); the honest statement that
   depth is DECLARED, and the conformance harness's heuristic check
   (Step 4) — an L2+/L3 assert that never touches the cluster during a
   shimmed run is flagged.
6. **Stability**: this is v1; additions are backward-compatible only;
   breaking changes require v2 and a deprecation window.

**Verify**: every claim in the doc has a `file:line` back-reference you
checked; `grep -c 'engine/scripts' docs/assert-abi-v1.md` ≥ 5.

### Step 2: Validate `ASSERTION_DETAIL` as JSON in `parse_assert_log`

In `output-contract.sh` (lines 99-102 region): after extracting the payload,
validate with `jq -e . >/dev/null 2>&1 <<<"$payload"` (jq is a hard engine
dependency). Valid → keep as `_PARSED_DETAIL`. Invalid → set
`_PARSED_DETAIL=""` and set a new `_PARSED_DETAIL_NOTE="invalid ASSERTION_DETAIL (not JSON); dropped"`
that `run-scenario.sh` appends into the assert's notes (find the
`parse_assert_log` call site and the notes assembly right after it). Update
the comment — it no longer stores opaque data.

Bats (extend the existing output-contract coverage — grep
`engine/scripts/tests` for `parse_assert_log`): valid JSON kept; invalid
dropped + note; last-wins unchanged; exit-code fallback unchanged.

**Verify**: `bats engine/scripts/tests` all pass; `shellcheck
engine/scripts/lib/output-contract.sh` exit 0.

### Step 3: Typed accessors + batched migration

Add to `engine/asserts/lib/assert-helpers.sh` (keep the no-side-effects
convention):

```bash
# assert_field <yq-path-suffix> [default]  — read a field of THIS assert
#   (uses $SCENARIO and $ASSERT_INDEX from the runner env)
# scenario_field <yq-path> [default]       — read any scenario field
```

Both wrap `yq` with the default-handling idiom the asserts already use
(`// "default"`), fail loudly if `SCENARIO`/`ASSERT_INDEX` are unset (clear
message pointing at the ABI doc). Unit-test them in
`engine/asserts/tests/assert-helpers.bats` (exists — extend).

Migrate engine asserts mechanically (`NS=$(yq ".asserts[$IDX].namespace" ...)`
→ `NS=$(assert_field namespace)`), in three batches with the FULL bats suite
run between batches:

- Batch A: `engine/asserts/[a-i]*.sh`
- Batch B: `engine/asserts/[j-r]*.sh`
- Batch C: the rest + anything sourcing patterns that don't fit (list them
  in the report if any assert resists mechanical migration — do not force).

One commit per batch. Behavior must be bit-identical: the per-assert bats
suites are the referee.

**Verify** (after each batch): `bats engine/scripts/tests engine/asserts/tests`
all pass; `shellcheck engine/asserts/*.sh engine/asserts/lib/*.sh` exit 0.

### Step 4: `assert-conformance.sh` harness

New `engine/scripts/assert-conformance.sh <assert-script> [fixture-scenario]`:

- Default fixture: add `engine/scripts/tests/fixtures/conformance-scenario.yaml`
  (minimal scenario with one assert entry of the script's type; reuse an
  existing fixture under `engine/asserts/tests/fixtures/` as the model).
- Builds a shim dir on PATH with fake `kubectl`, `helm`, `curl` that log
  their argv to `$SHIM_LOG` and return canned success (empty JSON list for
  `kubectl get -o json`, etc. — keep the canned surface minimal; extend only
  as real asserts need).
- Runs the assert exactly as the runner does (`bash <script> <fixture> 0`
  with the ABI env exported).
- Checks, each printed as `PASS`/`FAIL` lines, exit non-zero on any FAIL:
  1. process exits (timeout 30s — use the existing timeout idiom from
     `wait_with_backoff` rather than GNU `timeout`, which differs on macOS);
  2. stdout contains a valid `ASSERTION_RESULT` line OR the script relies on
     exit code (both are conformant; report which);
  3. any `ASSERTION_DETAIL` present is valid JSON;
  4. `# DEPTH:` header exists, is L0-L3, and matches the registry (reuse
     `check-custom-assertions.sh` logic by calling it for the single file if
     its interface allows, else duplicate the 3 checks);
  5. depth heuristic: if declared depth is L1+ the shim log must be
     non-empty (the assert touched a cluster tool); print as
     `WARN`, not `FAIL`, for L1 (some L1 asserts may legitimately inspect
     rendered output only) and `FAIL` for L2/L3 with an empty shim log.
- Wire into bats: `engine/scripts/tests/assert-conformance.bats` runs the
  harness against 3 representative engine asserts (`pods-ready.sh`, one
  L0/render assert, one L3 assert) and against a deliberately broken fixture
  script (no DEPTH header → FAIL).

**Verify**: the conformance command from the table → `CONFORMS`, exit 0;
the bats file passes; `shellcheck engine/scripts/assert-conformance.sh` → 0.

### Step 5: Point the linter at the doc + sync

- `check-custom-assertions.sh`: append ` (see docs/assert-abi-v1.md)` to its
  FAIL messages (one-line edits only).
- sync-engine.sh + `--check`; commit canonical + vendored together; run all
  gates.

## Test plan

- `assert-helpers.bats` — accessor unit tests (missing env, defaults,
  present values).
- Per-assert bats suites unchanged and green after each migration batch —
  they are the migration referee.
- Output-contract bats — detail validation cases (Step 2).
- `assert-conformance.bats` — harness self-test (Step 4).
- Python canary suite untouched and green.

## Done criteria

- [ ] `docs/assert-abi-v1.md` exists; claims carry file:line references
- [ ] `bats engine/scripts/tests engine/asserts/tests` exits 0 (incl. new suites)
- [ ] `shellcheck engine/scripts/*.sh engine/scripts/lib/*.sh engine/asserts/*.sh engine/asserts/lib/*.sh` exits 0
- [ ] `grep -rn 'stored as-is; no JSON validation' engine/scripts/lib/` → no output
- [ ] `grep -c 'assert_field\|scenario_field' engine/asserts/*.sh` shows the migration landed (most asserts ≥ 1)
- [ ] `bash engine/scripts/assert-conformance.sh engine/asserts/pods-ready.sh` → exit 0
- [ ] `uv run --directory engine/testgrid pytest -n 2` exits 0
- [ ] `sync-engine.sh --check` → in sync
- [ ] `plans/README.md` status row updated

## STOP conditions

Stop and report back (do not improvise) if:

- Any per-assert bats suite fails after a migration batch and the diff for
  that assert is not obviously mechanical — revert the batch, report the
  assert.
- An engine assert's field access can't be expressed via the two accessors
  (complex yq expressions, multi-doc reads) — leave it un-migrated and LIST
  it; do not grow the accessor API mid-plan.
- Consumer-visible behavior would change anywhere except the documented
  invalid-JSON-detail case — the exec ABI is frozen, not evolved.
- The conformance shim needs to model a tool beyond kubectl/helm/curl to
  avoid false FAILs on an engine assert (e.g. openssl in tls-cert-valid) —
  add ONLY that tool as a logging shim, and if more than two extra tools are
  needed, stop and report scope.

## Maintenance notes

- WS6 packs (bead 3g7) MUST cite `docs/assert-abi-v1.md` as the contract for
  pack-shipped asserts, and its search-path work must go through
  `resolve_assert_script` — flag any pack design that bypasses it.
- WS1 schema v2 (bead 3dn) owns making the schema's custom-assert branch
  reference the ABI doc.
- The depth heuristic (shim-log non-empty) is a heuristic — document
  pushback expected from authors of legitimate render-only L1 asserts; the
  WARN tier exists for exactly that.
- Reviewer focus: migration batches are truly mechanical (no logic edits
  smuggled in), accessors fail loudly on missing env, conformance harness
  has no network/cluster access.
