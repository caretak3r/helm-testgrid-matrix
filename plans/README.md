# Implementation Plans

Self-contained implementation plans produced by read-only advisor audits.
Each plan is written for an executor with **zero context from the audit
session**: all file paths, code excerpts, conventions, and verification
commands are inlined. Do not assume knowledge that isn't in the plan file.
Execute in the order below unless dependencies say otherwise. Each executor:
read the plan fully before starting, honor its STOP conditions, and update
your row when done.

- **Track 1 (001-003)**: written against `bfa3941` — all DONE.
- **Track 2 (004-010)**: written against `50d46e85` (2026-07-29).
- **Beads**: each plan maps to one `bd` issue (id in the plan's Status
  section; `TBD` rows are filled by the operator after filing).
- **Drift check**: every plan carries its own drift-check command in the
  executor preamble — run it first. If cited code has moved or changed
  materially, STOP and report.

## Verification gates (every plan runs the relevant subset)

```bash
# Python (from repo root)
uv run --directory engine/testgrid pytest -n 2
uv run --directory engine/testgrid mypy src/testgrid src/chart_test_swarm
uv run --directory engine/testgrid ruff check src/testgrid src/chart_test_swarm

# Shell
bats engine/scripts/tests engine/asserts/tests
shellcheck engine/scripts/*.sh engine/asserts/*.sh
```

CI (`.github/workflows/engine-ci.yml`) enforces bats, pytest, mypy, ruff,
shellcheck, helm-lint, and the vendored-bundle drift gate on every PR; plan
004 adds yamllint and the branch-protection handoff. Executors still run the
gates locally before declaring a plan done.

Any plan touching `engine/` must run
`engine/skills/chart-test-swarm/scripts/sync-engine.sh` and commit the
canonical + vendored copy together, or the `bundle-drift` CI job fails.

## Execution order & status

| Plan | Title | Bead | Priority | Effort | Depends on | Status |
|------|-------|------|----------|--------|------------|--------|
| 001 | `test` actually runs scenarios (stop reporting false PASS) | `chart-test-swarm-iab` | P0 | S | — | DONE |
| 002 | Remove host `eval`/`source` of scenario-derived values in probe asserts | `chart-test-swarm-bj7` | P0 | M | — | DONE |
| 003 | Gate + constrain the LLM fix loop's write-then-execute path | `chart-test-swarm-998` | P0 | M | — | DONE |
| 004 | CI enforcement gap: yamllint gate + branch-protection handoff | `chart-test-swarm-8xi` | P1 | S | — | TODO |
| 005 | result.yaml mechanical writer (atomic, yq-backed, one vocabulary) | TBD | P1 | M | — | TODO |
| 006 | One discovery owner: `test` resolves suites via dispatch `--porcelain` | TBD | P1 | M | — (soft: nightly-full bug bead) | TODO |
| 007 | Parallel workers in dispatch `--run` + private per-scenario kubeconfig | TBD | P1 | L | 005 | TODO |
| 008 | Fix loop staged-apply: gates, atomic promotion, `--require-approval` | TBD | P1 | M | — | TODO |
| 009 | Assert ABI v1: normative doc, conformance harness, validated detail | TBD | P2 | M | — (schedule with WS6 `3g7`) | TODO |
| 010 | Self-contained wheel: engine embedded, packaged-mode CI, templates | TBD | P2 | L | 004 (Step 5 also gated on 006) | TODO |

Status values: TODO | IN PROGRESS | DONE | BLOCKED (with one-line reason) |
REJECTED (with one-line rationale).

## Dependency notes

- **007 requires 005**: parallel workers merge per-worker results into the
  run-level `result.yaml`; that is only safe on 005's atomic tmp+`mv` writer.
  Do not start 007 before 005 lands.
- **010 requires 004**: the packaged-wheel smoke job lands in the CI workflow
  004 finalizes. 010's Step 5 (consumer CI templates switch to package
  install) is additionally gated on 006 — pre-006 the CLI's suite semantics
  are wrong, so templates must not route through it yet.
- **006 relates to WS1 schema v2 (bead `3dn`)**: 006 unifies WHO interprets
  suites (the dispatcher); 3dn owns evolving WHAT a suite/tag is. The
  `--porcelain` contract is the seam 3dn and matrix generation (bead `0he`)
  should build on. A standalone bug bead for the nightly-full suite mismatch
  may land before 006 — 006 expects and absorbs it.
- **009 relates to WS6 pluggable packs (bead `3g7`)**: freeze the assert ABI
  before packs multiply the consumer surface; pack-shipped asserts must cite
  `docs/assert-abi-v1.md` and resolve through `resolve_assert_script`.
- **006/007 both edit `dispatch-swarm.sh`** (disjoint hunks: dry-run block
  vs `--run` phase) and **006/008 both edit `test_cmd.py`** (discovery vs
  fix sub-loop) — either merge order works, rebase carefully.
- **008 is independent** — parallelizable with 005/006/007 by a second
  executor.

## Findings considered and rejected

Recorded so nobody re-audits these:

- **"Parallelism needs a new execution architecture" (XL, 8-12 wk)** —
  rejected. Cluster names are already RUN_ID-slug-scoped and collision-free,
  engine kubectl/helm calls are already context-pinned
  (`run-scenario.sh:198-204`); the real blockers were the global
  kubeconfig mutation and the non-atomic summary writer. Plans 005+007 cover
  it at ~M+L.
- **"Unify the two orchestration planes into one" (XL, 6-10 wk)** —
  rejected in favor of demote-and-compose (006): `test` keeps its
  shared-cluster fast lane and delegates discovery/suite semantics to the
  dispatcher via `--dry-run --porcelain`. Full unification buys little more
  and risks both planes.
- **"Replace the result.yaml text protocol with a new artifact abstraction"
  (XL, 6-10 wk incl. migration)** — rejected. `reports/` artifacts are
  ephemeral run outputs, not a database; no historical migration exists.
  Keeping YAML with a mechanical yq-backed writer (005) preserves every
  reader.
- **"Repackage distribution end-to-end" (XL, 6-10 wk)** — rejected. Engine
  scripts already resolve everything relative to `BASH_SOURCE`, so the trio
  travels inside a wheel as-is (010 at L); release mechanics stay with epic
  `ayf`.
- **"LLM fix loop needs a full security boundary redesign" (XL, 6-12 wk)** —
  rejected. Source fencing (bead `dij`) and the non-executable write
  allowlist (bead `998`) already shipped; 008 adds the missing staged-apply,
  gates, and approval option at M.
- **`run_cmd.py` brief-only dispatch** — by design (agent-driven mode), per
  plan 001's maintenance note. Do not "fix" it to execute.
- **Filename-based assert resolution (`resolve_assert_script`)** — by
  design and centralized; 009 freezes it as ABI v1 rather than typing it
  away. Behavioral depth beyond declaration is irreducible; the conformance
  harness's heuristic is the honest ceiling.
- **macOS CI leg** — rejected on purpose (GitHub macOS runners ship bash
  3.2; the engine's VAL-ENGINE-039 preflight rejects it — see the comment at
  the top of `engine-ci.yml`). Local macOS dev uses brew bash >= 4.
- **Reformatting the aligned-colon YAML style** — rejected; the alignment in
  the suites table and shipped CI templates is deliberate. Plan 004 relaxes
  yamllint's `colons`/`commas` padding rules instead.
- **`test_cmd.py`'s generic fix prompt carries no failure evidence** — noted
  as currently-by-design (it means that entry point is not an injection
  bridge today); enriching it with fenced evidence is a possible follow-up
  AFTER 008's gates exist, never before.
