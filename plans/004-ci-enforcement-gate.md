# Plan 004: Close the CI enforcement gap — yamllint gate + branch-protection handoff

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 50d46e85..HEAD -- .github/workflows/engine-ci.yml .yamllint`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Bead:** chart-test-swarm-8xi (existing)
- **Priority**: P1
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: dx
- **Planned at**: commit `50d46e85`, 2026-07-29

## Why this matters

CI enforcement mostly exists already: `.github/workflows/engine-ci.yml` runs
bats, pytest, mypy, ruff, shellcheck (pinned 0.11.0), helm-lint, and a
vendored-bundle drift check on every PR and push to main. Bead 8xi is "done
except the yamllint gate and the branch-protection toggle" — this plan closes
exactly those two gaps and nothing else. Do NOT rebuild the workflow from
scratch. Without the yamllint job, scenario YAMLs and shipped CI templates can
rot silently; without branch protection, all seven existing jobs are advisory.

## Current state

- `.github/workflows/engine-ci.yml` — the enforcing workflow. Jobs today:
  `bats`, `pytest`, `mypy`, `ruff`, `shellcheck`, `helm-lint`, `bundle-drift`.
  Triggers: `pull_request` + `push: branches: [main]`. It is deliberately
  ubuntu-latest only (top-of-file comment: GitHub's macOS runners ship bash
  3.2, which the engine's VAL-ENGINE-039 preflight rejects — keep it that way).
  There is NO yamllint job.
- `.yamllint` — root config already exists (extends `default`, line-length 200,
  document-start disabled, truthy relaxed, `key-duplicates: enable`). Its
  `colons`/`commas` rules are at yamllint defaults.
- Pre-existing violations, measured at the planned-at commit with
  `yamllint -c .yamllint .github/workflows engine/templates/ci examples/sample-product-chart/chart-test-swarm.yaml examples/sample-product-chart/chart-test/scenarios`:
  exactly 14 errors in 3 files, ALL of them alignment padding
  (`too many spaces after colon` / `too many spaces after comma`):
  - `engine/templates/ci/github-nightly.yml` — 6 (e.g. line 16 `ENGINE_REF:  v0.1.0`)
  - `engine/templates/ci/github-pr.yml` — 4 (same aligned-value style)
  - `examples/sample-product-chart/chart-test-swarm.yaml` — 4 (the suites
    table, e.g. line 5 `pr-subset:        { tag_filter: [pr-subset],        max_minutes: 15 }`)

  The alignment is deliberate house style (values lined up as a table). The
  scenario YAMLs and `.github/workflows/` are clean. This plan keeps the style
  and relaxes the two padding rules instead of reformatting shipped templates.
- Branch protection is a GitHub *settings* object, not a repo file. It cannot
  be verified or changed from the working tree. It is handled as an operator
  handoff (Step 3) — the executor does NOT run those commands.
- Tool install pattern to copy: the existing `bats` job installs
  `check-jsonschema` via `pipx install check-jsonschema`. Use the same pattern
  for yamllint.

## Commands you will need

| Purpose | Command | Expected on success |
|---------|---------|---------------------|
| Lint the yamllint target set | `yamllint -c .yamllint .github/workflows engine/templates/ci examples/sample-product-chart/chart-test-swarm.yaml examples/sample-product-chart/chart-test/scenarios` | exit 0, no output (after Step 1) |
| Lint the workflow you edited | `yamllint -c .yamllint .github/workflows/engine-ci.yml` | exit 0 |
| Full local gates (unchanged code must stay green) | `uv run --directory engine/testgrid pytest -n 2` | all pass |

yamllint 1.38.0 is on the dev box at `/opt/homebrew/bin/yamllint`. If missing:
`brew install yamllint` (dev) / `pipx install yamllint` (CI).

## Scope

**In scope** (the only files you should modify):
- `.yamllint`
- `.github/workflows/engine-ci.yml`
- `plans/README.md` (status row only)

**Out of scope** (do NOT touch, even though they look related):
- `engine/templates/ci/github-pr.yml`, `engine/templates/ci/github-nightly.yml`,
  `examples/sample-product-chart/chart-test-swarm.yaml` — do NOT reformat
  their alignment padding; the config change in Step 1 makes them pass as-is.
- `.github/workflows/template-dogfood.yml`, `.github/workflows/pages.yml`.
- `examples/sample-product-chart/chart/templates/**` — Go-templated YAML;
  never add it to the yamllint target set, it is not parseable YAML.
- `engine/skills/chart-test-swarm/engine/**` — vendored copy; the canonical
  files are linted, `bundle-drift` proves the copy matches.
- Everything under `engine/` — this plan touches no engine files, so the
  sync-engine step other plans need does NOT apply here.

## Git workflow

- Branch: `advisor/004-ci-enforcement-gate`
- Conventional commits, matching repo style (see `git log --oneline`, e.g.
  `fix(ci): make shipped consumer CI templates actually fail on FAIL (5dw, P1)`).
  Suggested: `ci: add yamllint gate; relax colons/commas padding (8xi)`
- Do NOT add any Claude/AI attribution trailers or session URLs to commit messages.
- Do NOT push or open a PR — the operator handles delivery (public repo;
  push = publish).

## Steps

### Step 1: Relax the two padding rules in `.yamllint`

In `.yamllint`, replace the `colons: enable` line (comment above it reads
`# Colons: default is fine.`) with, and add a `commas` rule beside it:

```yaml
  # Colons/commas: allow alignment padding (the suites table in
  # chart-test-swarm.yaml and the shipped CI templates align values).
  colons:
    max-spaces-after: -1
  commas:
    max-spaces-after: -1
```

Keep every other rule exactly as-is (notably `key-duplicates: enable` and
`trailing-spaces: enable`).

**Verify**:
`yamllint -c .yamllint .github/workflows engine/templates/ci examples/sample-product-chart/chart-test-swarm.yaml examples/sample-product-chart/chart-test/scenarios`
→ exit 0, zero findings. If findings remain, they are NOT part of the known
14 — see STOP conditions.

### Step 2: Add a `yamllint` job to `engine-ci.yml`

Append a job alongside the existing ones (same layout as `ruff`/`helm-lint`):

```yaml
  yamllint:
    name: yamllint
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Install yamllint
        run: pipx install yamllint
      # Explicit target list, on purpose:
      # - chart/templates/** is Go-templated YAML and must never be linted;
      # - engine/skills/chart-test-swarm/engine/** is the vendored copy —
      #   lint the canonical source, bundle-drift proves the copy matches.
      - name: Run yamllint
        run: |
          yamllint --version
          yamllint -c .yamllint \
            .github/workflows \
            engine/templates/ci \
            examples/sample-product-chart/chart-test-swarm.yaml \
            examples/sample-product-chart/chart-test/scenarios
```

**Verify**: `yamllint -c .yamllint .github/workflows/engine-ci.yml` → exit 0.
Then run the job's own command locally (the block above) → exit 0.

### Step 3: Branch-protection handoff (operator-only — do NOT execute)

Add nothing to the repo for this step. In your completion report, include this
operator checklist verbatim so the operator can flip the toggle:

```bash
# Operator (requires admin on the GitHub repo) — require all 8 checks on main:
gh api -X PUT "repos/{owner}/{repo}/branches/main/protection" \
  --input - <<'JSON'
{
  "required_status_checks": {
    "strict": true,
    "contexts": [
      "bats (engine shell suite)", "pytest (testgrid)", "mypy (testgrid)",
      "ruff (testgrid)", "shellcheck", "helm lint (sample chart)",
      "bundle drift (vendored engine)", "yamllint"
    ]
  },
  "enforce_admins": false,
  "required_pull_request_reviews": null,
  "restrictions": null
}
JSON
```

The contexts must match the job `name:` fields in `engine-ci.yml` — if you
renamed anything in Step 2, update the list accordingly in your report.

## Test plan

This plan adds a lint gate, not code — the "tests" are the lint runs
themselves:

- Step 1 verify command exits 0 on the full target set.
- Step 2's job command run locally exits 0.
- Negative check (proves the gate bites): `printf 'a: 1\na: 2\n' > /tmp/dup.yaml && yamllint -c .yamllint /tmp/dup.yaml; rm /tmp/dup.yaml`
  → non-zero exit with a `key-duplicates` error.
- `uv run --directory engine/testgrid pytest -n 2` still all-pass (nothing in
  Python changed; this is a canary against accidental edits).

## Done criteria

- [ ] `yamllint -c .yamllint .github/workflows engine/templates/ci examples/sample-product-chart/chart-test-swarm.yaml examples/sample-product-chart/chart-test/scenarios` exits 0
- [ ] `grep -n 'yamllint:' .github/workflows/engine-ci.yml` shows the new job
- [ ] `git diff --stat` shows ONLY `.yamllint`, `.github/workflows/engine-ci.yml`, `plans/README.md` modified
- [ ] Completion report contains the Step 3 operator checklist
- [ ] `plans/README.md` status row updated

## STOP conditions

Stop and report back (do not improvise) if:

- After Step 1, the target set still reports findings — that means files
  changed since `50d46e85` and the new findings are NOT the known 14
  alignment errors. Do not mass-reformat YAML files to silence them.
- `engine-ci.yml` no longer contains the seven jobs listed in "Current state"
  (workflow was restructured since planning).
- You feel the urge to add `examples/sample-product-chart/chart/` or
  `engine/skills/` to the lint targets — that is out of scope by design.

## Maintenance notes

- When new scenario categories or template directories are added, extend the
  explicit target list in the yamllint job — it will not pick them up
  automatically outside the listed paths.
- Plan 010 adds a packaged-mode CI job to this same workflow; it depends on
  this plan only in the sense that the workflow is the shared home.
- Reviewer focus: confirm the relaxed rules are limited to `colons`/`commas`
  padding and that `key-duplicates`/`trailing-spaces` stayed enforced.
- Branch protection remains operator-owned; if job names change later, the
  required-contexts list on GitHub must be updated by hand or PRs will wedge.
