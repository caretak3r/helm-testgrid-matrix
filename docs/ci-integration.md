# CI integration

The engine ships two ready-to-copy GitHub Actions workflow templates:

| Template | When | Suite | Wall-clock cap |
|----------|------|-------|----------------|
| `engine/templates/ci/github-pr.yml`      | every PR touching `chart/**` or `chart-test/**` | `pr-subset`    | 20 min |
| `engine/templates/ci/github-nightly.yml` | nightly cron + manual dispatch                  | `nightly-full` | 90 min |

## Before you start

Your chart repository must contain these items:

- `helm-testgrid-matrix.yaml` at the repository root.
- Scenarios under `chart-test/scenarios/`.
- At least one scenario tagged `pr-subset`. The PR template runs it.
- At least one scenario tagged `nightly`. The nightly template runs it.
- The chart at `chart/` or at the repository root.

To create these items, run `helm-testgrid-matrix init` in the repository root.

The nightly template checks out the `main` branch. If your default branch has another name,
change `ref: main` in `github-nightly.yml`. The PR template runs on any pull request that changes `chart/**` or `chart-test/**`.
If your chart is at the repository root, edit the `paths` list in `github-pr.yml`.

If you only need a one-time answer for your chart, use the single-command `check` path.
See [byo-chart-check.md](byo-chart-check.md).

## Wiring it up

1. Pin the engine: until the first release ships (bead
   `chart-test-swarm-ayf.1`), set `ENGINE_REF` to a full commit SHA of the
   engine repo or your mirror (`git ls-remote <engine-repo> main`). Once
   releases exist, pin the release tag instead.
2. Copy both templates into your chart repo's `.github/workflows/`.
3. Edit `ENGINE_REPO` to point at your fork / mirror, and `ENGINE_REF` to the
   SHA from step 1. The shipped `REPLACE_WITH_ENGINE_COMMIT_SHA` placeholder
   fails the engine checkout until you do.
4. Make sure the items in [Before you start](#before-you-start) exist
   in your chart repo (see `scenario-authoring.md`).
5. Commit + open a PR — the `pr-subset` workflow exercises itself.

## How the CI runner differs from local

Locally, `make swarm` writes briefs for interactive agents. In CI the
templates pass `--run` to `dispatch-swarm.sh`, which executes every matched
scenario itself on fresh kind clusters and writes per-scenario `result.yaml`
under `$REPORTS_DIR/$RUN_ID/`; `aggregate.sh` then enforces the strict exit
contract (CSV + dashboard + non-zero exit on any unexpected non-green
status; see [When to fail the CI job](#when-to-fail-the-ci-job)).

## Job summary

Each template has a `Job summary` step that runs even when an earlier step fails.
It writes one table row for each scenario `result.yaml` to the job summary page.
Columns are scenario id, status, fail stage, and the first line of the failure message.
If the engine wrote no `result.yaml`, the summary says so. The step never changes the job result.

## Publishing the dashboard

`github-nightly.yml` uses `peaceiris/actions-gh-pages@v4` (pinned by commit
SHA in the template) to push the generated dashboard to the `gh-pages`
branch with `keep_files: true`, so every nightly's dashboard stays
available under
`https://<org>.github.io/<repo>/run-<id>/`.

The PR template uploads dashboards as workflow artifacts only (no
public publishing) — comment a link to the artifact from PR-bot if
you want reviewers to see it inline.

## Docker Hub rate limit

A run can fail when kind pulls its node image:

```text
failed to fetch oauth token: unexpected status from POST request to https://auth.docker.io/token: 429 Too Many Requests
```

Cause: Docker Hub limits anonymous pulls for each runner address. Shared CI runners
often reach that limit.

Cure: make a Docker Hub personal access token. Give it the permission **Repo Public Read-only**
because the jobs pull only public images. When the jobs pull private images, give it
**Repo Read-only**. Never use a token with write permission: a leaked token could then push to
your repositories. The permission names are the names on the Docker page
[Access token reference](https://docs.docker.com/security/access-tokens/reference).
Add two repository secrets, `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`. Each template has
a step `Log in to Docker Hub (optional)` before the first step that creates a cluster. Only that step gets the two secrets, in its own
`env`. When one of them is empty, the step prints a message and exits 0, and the job is
unchanged. Otherwise it runs `docker login --password-stdin`. `docker login` keeps the
credential in the Docker configuration of the runner until the job ends. The token is never
printed.

## Secrets

Scenarios are checked into source — never put credentials there.
Two patterns:

- **Fixtures from secrets**: have CI write a values-override file from
  a secret before dispatch. The scenario references that file via
  `product.values`.
- **`--set` in scenario**: for non-secret overrides (image tags,
  feature flags) — keep them in the scenario YAML itself.

## When to fail the CI job

`aggregate.sh` is the gate. It writes the CSV and dashboard, then exits
non-zero if any scenario not tagged `expected-fail` has a failing result. The
shipped `github-pr.yml` / `github-nightly.yml` templates end on `aggregate.sh`,
so a failing scenario fails the job with no extra wiring.

These fail the job:

- `FAIL`, `PARTIAL`, `INTERRUPTED`.
- An unreadable result: a `result.yaml` that does not parse becomes a `FAIL`
  row with `fail_stage: result-parse`. An unparseable
  `scenarios-snapshot.yaml` stops `aggregate.sh` with an error.
- `UNTESTED`: a scenario in the snapshot with no result, unless
  `CTS_AGGREGATE_STRICT_UNTESTED=0`.
- `AUTHORED` on a scenario whose snapshot provider is not `gke`, `eks` or `aks`.
- Any other or empty status.

These pass:

- `PASS`, `SKIP`.
- `AUTHORED` on a `gke`, `eks` or `aks` scenario. These are authored only and
  never executed; `dispatch-swarm.sh --run` records them without a cluster.

`dispatch-swarm.sh --run` itself exits 0 when scenarios fail. Its run-level
`result.yaml` counts them in `fail:`, and a scenario that leaves no
`result.yaml` is recorded `FAIL`, never `PASS`.

To exempt a transitional scenario you haven't fixed yet, tag it `expected-fail`
in its scenario YAML:

```yaml
tags: [pr-subset, expected-fail]
```

A failing result on an `expected-fail` scenario is reported but does not fail
the job; every other failing result still does.

Two environment switches on the aggregate step relax the gate:

- `CTS_AGGREGATE_STRICT=0`: report only. Every result is shown and the job
  never fails.
- `CTS_AGGREGATE_STRICT_UNTESTED=0`: for a deliberate subset rerun. `UNTESTED`
  scenarios are still listed but do not fail the job.
