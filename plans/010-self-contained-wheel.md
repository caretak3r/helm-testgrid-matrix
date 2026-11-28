# Plan 010: Self-contained wheel — ship the shell engine inside the Python package

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 50d46e85..HEAD -- engine/testgrid/pyproject.toml engine/testgrid/src/chart_test_swarm/commands engine/templates/ci engine/skills/chart-test-swarm/scripts/sync-engine.sh`
> Plans 005-008 may have landed (command-file churn) — expected. Anything
> restructuring packaging or the script-resolution helpers: compare the
> "Current state" excerpts before proceeding; on a mismatch, STOP.

## Status

- **Bead:** chart-test-swarm-9ms
- **Priority**: P2
- **Effort**: L
- **Risk**: MED
- **Depends on**: plans/004-ci-enforcement-gate.md (the packaged-mode CI job
  lands in the workflow 004 finalizes). Template rewrite (Step 5) lands best
  AFTER plans/006 (single suite resolver) — see that step's gate.
- **Category**: migration (owned by epic `chart-test-swarm-ayf`,
  releases/docs/spec — this plan IS that epic's engineering story; record
  progress on the bead)
- **Planned at**: commit `50d46e85`, 2026-07-29

## Why this matters

The Python package installs console scripts that cannot run outside a full
repo checkout: the wheel contains only the two Python packages, and every
command locates `engine/scripts/*` by walking up from its own source file
assuming a repository-shaped tree. Consumers therefore acquire the engine by
checking out the whole repo at a git ref, and the skill bundle carries a
second full copy kept honest by a sync script + CI drift gate. Embedding
`engine/scripts`, `engine/asserts`, and `engine/templates` in the wheel makes
`uv tool install` / `pipx install` a complete acquisition path, turns version
pinning into a package version, and shrinks (without yet deleting) the copy-
sync surface.

**NOT in this plan**: `init.sh:4` hardcodes
`REPO_ROOT="/Users/rohit/Documents/chart-test-swarm"` — a plain bug, but it
is covered by the operator's standalone bug bead, NOT this plan. Do not touch
`init.sh` here; if it is still hardcoded when you start, leave it.

## Current state

- `engine/testgrid/pyproject.toml`:
  - Lines 13-15: console scripts `testgrid` and `chart-test-swarm`.
  - Lines 26-31: hatchling build;
    `packages = ["src/testgrid", "src/chart_test_swarm"]` — the wheel ships
    ONLY Python code today.
- Script resolution — THREE near-identical private helpers walk the tree:
  - `engine/testgrid/src/chart_test_swarm/commands/run_cmd.py:43` —
    `_resolve_engine_script`:

    ```python
    env_override = os.environ.get("CTS_ENGINE_SCRIPTS_DIR")
    if env_override:
        return Path(env_override) / name
    this_file = Path(__file__).resolve()
    engine_dir = this_file.parents[3]  # commands → chart_test_swarm → src → testgrid
    root_dir = engine_dir.parents[1]   # testgrid → engine → root
    return root_dir / "engine" / "scripts" / name
    ```

  - `fix_cmd.py:52` and `dashboard_cmd.py:41` — same pattern. The
    `CTS_ENGINE_SCRIPTS_DIR` env override is load-bearing: the entire pytest
    suite stubs the engine through it. Whatever changes, env stays FIRST.
- `engine/skills/chart-test-swarm/scripts/sync-engine.sh` — the copy
  mechanism. `NOT_BUNDLED` exclusion list (lines ~38-48): `skills`,
  `__pycache__`, `*.pyc`, `.venv`, `.ruff_cache`, `.mypy_cache`,
  `.pytest_cache`, `dist`, `uv.lock`. Sync is `rsync -a --delete` with those
  exclusions; `--check` is `diff -rq`. CI's `bundle-drift` job runs
  `sync-engine.sh --check`.
- Consumer CI templates acquire by repo checkout:
  `engine/templates/ci/github-pr.yml` lines 17-33 (`ENGINE_REPO:
  yourorg/chart-test-swarm`, `ENGINE_REF: v0.1.0`, `actions/checkout` of the
  engine repo into `engine/`); `github-nightly.yml` lines 14-32 same shape.
- Engine scripts locate their OWN neighbors relative to `BASH_SOURCE` (e.g.
  run-scenario.sh:63-66: `SCRIPT_DIR`, `ENGINE_DIR`, `ASSERTS_DIR`), so the
  scripts/asserts/templates trio travels as long as the RELATIVE layout
  (`X/scripts`, `X/asserts`, `X/templates`) is preserved — which is exactly
  what gets embedded.
- CI workflow home: `.github/workflows/engine-ci.yml` (jobs bats/pytest/
  mypy/ruff/shellcheck/helm-lint/bundle-drift, plus yamllint after plan 004).
- Verified toolchain: hatchling (build-backend), `uv build` available via
  the repo's uv toolchain; Python 3.12.

## Commands you will need

| Purpose | Command | Expected on success |
|---------|---------|---------------------|
| Build the wheel | `uv build --directory engine/testgrid` | wheel + sdist under `engine/testgrid/dist/` |
| Inspect the wheel | `unzip -l engine/testgrid/dist/testgrid-*.whl \| grep _engine \| head` | scripts/asserts/templates entries present (after Step 1) |
| Python tests | `uv run --directory engine/testgrid pytest -n 2` | all pass |
| Types / lint | `uv run --directory engine/testgrid mypy src/testgrid src/chart_test_swarm` / `ruff check ...` | exit 0 |
| Shell canary | `bats engine/scripts/tests engine/asserts/tests` | all pass |
| Packaged smoke (after Step 3) | see Step 3's script | resolver returns in-wheel path |
| Re-sync vendored engine | `engine/skills/chart-test-swarm/scripts/sync-engine.sh && ... --check` | in sync |

## Scope

**In scope** (the only files you should modify/create):
- `engine/testgrid/pyproject.toml`
- `engine/testgrid/src/chart_test_swarm/_engine_locator.py` (create)
- `engine/testgrid/src/chart_test_swarm/commands/{run_cmd,fix_cmd,dashboard_cmd}.py`
  (swap to the shared locator; keep thin aliases)
- `engine/testgrid/tests/` (locator tests + packaged-mode test)
- `.github/workflows/engine-ci.yml` (one new job)
- `engine/templates/ci/github-pr.yml`, `engine/templates/ci/github-nightly.yml`
  (Step 5, gated)
- `engine/skills/chart-test-swarm/engine/**` (via sync-engine.sh only)
- `plans/README.md` (status row)

**Out of scope** (do NOT touch):
- `init.sh` (standalone bug bead — see above).
- Deleting or restructuring the skill bundle / sync-engine.sh — the bundle
  keeps working exactly as today; delegating it to the installed CLI is a
  follow-up under epic ayf.
- Publishing to PyPI, creating GitHub Releases, tagging — operator-owned
  release mechanics; this plan only makes the artifact self-contained.
- `.github/workflows/template-dogfood.yml` — it dogfoods the checkout-based
  template; leave it until Step 5's template change is proven, then a
  follow-up bead updates dogfooding.

## Git workflow

- Branch: `advisor/010-self-contained-wheel`
- Conventional commits, repo style. Suggested:
  `build(wheel): embed engine scripts/asserts/templates via force-include` /
  `refactor(cli): one engine locator (env > packaged > repo-walk)` /
  `ci: packaged-mode smoke job`
- No Claude/AI attribution trailers or session URLs.
- Do NOT push or open a PR — operator handles delivery.
- Engine-touching commits include the re-synced vendored copy.

## Steps

### Step 1: Embed the engine trio in the wheel

In `engine/testgrid/pyproject.toml` add:

```toml
[tool.hatch.build.targets.wheel.force-include]
"../scripts"   = "chart_test_swarm/_engine/scripts"
"../asserts"   = "chart_test_swarm/_engine/asserts"
"../templates" = "chart_test_swarm/_engine/templates"
```

(paths are relative to `engine/testgrid/`; the trio lands under one
`_engine/` root so the scripts' relative-layout assumption holds). Exclusions:
the trio contains `tests/` directories — decide deliberately: EXCLUDE
`scripts/tests` and `asserts/tests` from the wheel via hatch's
`[tool.hatch.build.targets.wheel]` `exclude` patterns (`**/tests`,
`**/__pycache__`, `**/*.pyc`) — keep the shipped artifact lean; note that
sync-engine.sh's `NOT_BUNDLED` list is the conceptual sibling (it excludes
caches/venv, keeps tests — different consumers, so different lists are OK,
but say so in a comment referencing sync-engine.sh).

**Verify**: `uv build --directory engine/testgrid` succeeds; the unzip
inspection shows `chart_test_swarm/_engine/scripts/run-scenario.sh`,
`_engine/asserts/pods-ready.sh`, `_engine/templates/scenario.schema.json`
present and NO `_engine/scripts/tests/` entries. If hatchling rejects
parent-relative force-include paths, STOP (see STOP conditions).

### Step 2: One locator, three-step resolution

Create `engine/testgrid/src/chart_test_swarm/_engine_locator.py`:

```python
def resolve_engine_script(name: str) -> Path:
    """Locate engine/scripts/<name>.

    Order: 1) CTS_ENGINE_SCRIPTS_DIR env (tests, overrides) — unchanged,
    always first. 2) the packaged copy (chart_test_swarm/_engine/scripts/,
    present in installed wheels). 3) repo-walk (dev checkout).
    """
```

- Packaged step: `importlib.resources.files("chart_test_swarm") / "_engine" / "scripts"`,
  guarded by an existence check (in a dev checkout `_engine/` does not
  exist, so resolution falls through to the repo walk).
- Repo-walk step: the exact `parents[3]`/`parents[1]` logic from
  `run_cmd.py:43-59`, unchanged.
- Also export `resolve_engine_dir()` (returns the engine ROOT — scripts'
  siblings `asserts/`/`templates/` derive from it) for callers that need
  more than scripts.
- In `run_cmd.py`, `fix_cmd.py`, `dashboard_cmd.py`: replace each private
  `_resolve_engine_script` body with a delegation to the shared function
  (keep the module-level names — other code and tests reference them).

Locator unit tests (`engine/testgrid/tests/test_engine_locator.py`):
env-override wins; packaged dir wins over repo-walk when present (create a
fake `_engine/scripts` via monkeypatched `importlib.resources`); repo-walk
fallback returns the real repo path in the dev checkout.

**Verify**: `uv run --directory engine/testgrid pytest -n 2` all pass
(the whole suite is a regression net for the env-first contract);
mypy + ruff exit 0.

### Step 3: Packaged-mode smoke test

Add `engine/testgrid/tests/test_packaged_wheel.py`, marked to skip unless
`CTS_PACKAGED_TESTS=1` (packaged builds are too slow for the default lane):

1. `uv build` the wheel into a tmp dir;
2. create a venv (`python -m venv`), `pip install` the wheel;
3. run `chart-test-swarm --help` from that venv → exit 0;
4. run a one-liner in that venv importing the locator and asserting the
   resolved `run-scenario.sh` path is inside `site-packages` and the file is
   readable;
5. `bash <resolved>/verify.sh --help 2>/dev/null || true` is NOT required —
   keep the smoke to resolution + help; live engine runs from site-packages
   are follow-up territory.

Add the CI job to `.github/workflows/engine-ci.yml` (pattern-match the
`pytest` job: checkout, setup-python 3.12, setup-uv):

```yaml
  packaged-wheel:
    name: packaged wheel smoke
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with: { python-version: "3.12" }
      - uses: astral-sh/setup-uv@v5
      - name: Packaged-mode tests
        working-directory: engine/testgrid
        run: CTS_PACKAGED_TESTS=1 uv run pytest tests/test_packaged_wheel.py -v
```

**Verify**: `CTS_PACKAGED_TESTS=1 uv run --directory engine/testgrid pytest tests/test_packaged_wheel.py -v`
→ passes locally.

### Step 4: Sync + full gates checkpoint

sync-engine.sh + `--check`; commit; run every gate. (Do this BEFORE Step 5 —
Steps 1-3 are the self-contained core and must be green standalone.)

### Step 5: CI templates acquire via package install (GATED)

Gate: proceed only if plan 006 is DONE (check `plans/README.md`). The
templates drive the dispatcher directly; with a wheel-embedded engine the
sane consumer entry is the CLI, and pre-006 the CLI's suite semantics are
wrong. If 006 is not done: SKIP this step, mark it deferred in your report
and in `plans/README.md` notes — Steps 1-4 stand alone.

In both `engine/templates/ci/github-pr.yml` and `github-nightly.yml`:

- Replace the engine-checkout step (pr.yml lines 27-33 / nightly.yml
  lines 27-32) with:

  ```yaml
  - name: Install chart-test-swarm
    run: >
      pipx install
      "git+https://github.com/${ENGINE_REPO}@${ENGINE_REF}#subdirectory=engine/testgrid"
  ```

  (git-based install — no PyPI dependency; `ENGINE_REF` pins a tag exactly
  as today. PyPI publishing is epic-ayf follow-up; when it exists the line
  becomes `pipx install chart-test-swarm==$VERSION`.)
- Replace direct `engine/scripts/...` invocations in the template steps with
  their CLI equivalents (`chart-test-swarm run`/`test`/`dashboard` — map
  each step; where a step has no CLI equivalent, STOP: that is a real gap to
  report, not to work around with a checkout).
- Keep `REPORTS_DIR` env wiring and the artifact-upload steps unchanged.

**Verify**: `yamllint -c .yamllint engine/templates/ci` → exit 0 (plan 004's
relaxed config); template semantics review against
`.github/workflows/template-dogfood.yml`'s documented step list (its header
comments enumerate what must be preserved) — record the mapping in your
report. File a follow-up bead to update the dogfood workflow to the
install-based template.

## Test plan

- `test_engine_locator.py` — three-step resolution unit tests (Step 2).
- `test_packaged_wheel.py` — build/install/resolve smoke, opt-in env-gated
  (Step 3), wired into CI as its own job.
- Full existing pytest suite green — proves the env-first contract survived
  the locator swap (every CLI test depends on it).
- bats + shellcheck untouched and green (no shell edits in this plan).

## Done criteria

- [ ] Wheel contains `chart_test_swarm/_engine/{scripts,asserts,templates}` and no `tests/`/cache entries (unzip inspection)
- [ ] `grep -n 'def _resolve_engine_script' engine/testgrid/src/chart_test_swarm/commands/*.py` → three thin delegations (or aliases), single implementation in `_engine_locator.py`
- [ ] Full gates green: pytest (incl. locator tests), mypy, ruff, bats, shellcheck
- [ ] `CTS_PACKAGED_TESTS=1` packaged test passes locally; `packaged-wheel` job present in engine-ci.yml
- [ ] Step 5 either done (templates yamllint-clean, CLI-based) or explicitly deferred with the 006 gate stated
- [ ] `init.sh` untouched (`git diff --stat` shows no init.sh)
- [ ] `sync-engine.sh --check` → in sync
- [ ] `plans/README.md` status row updated

## STOP conditions

Stop and report back (do not improvise) if:

- hatchling rejects the parent-relative `force-include` paths (`../scripts`)
  in this hatchling version — do NOT switch build backends or vendor a copy
  of the scripts into `src/`; report with the exact error (a build-hook
  script that stages the trio pre-build is the likely fix, but it must be
  designed, not improvised).
- The packaged resolver breaks any existing pytest (env-first order
  violated) twice after a fix attempt.
- A template step has no CLI equivalent in Step 5 — that is a product gap
  for epic ayf, not something to paper over with a partial checkout.
- Wheel size or content surprises you (e.g. fixtures ballooning it past a
  few hundred KB) — inspect, report, decide with the operator.
- Anything requires publishing (PyPI, release tags) — operator-only.

## Maintenance notes

- Epic ayf owns the rest of the release story: PyPI publishing, versioning
  discipline (the pyproject version is 0.1.0 and has never moved),
  CHANGELOG, and eventually pointing the skill bundle at the installed CLI
  so sync-engine.sh's copy shrinks to the skill's own files.
- The vendored-copy drift gate becomes DOUBLY important: the wheel embeds
  engine files at BUILD time, so a stale checkout builds a stale wheel —
  release builds must happen from a clean, synced tree (CI-built artifacts
  only; note this in the eventual release runbook).
- Reviewer focus: env-first resolution preserved (test-suite stub mechanism
  depends on it), no `tests/` in the wheel, Step 5's step-by-step mapping
  against the dogfood workflow's preserved-semantics list.
