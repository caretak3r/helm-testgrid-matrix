# CI integration

The engine ships two ready-to-copy GitHub Actions workflow templates:

| Template | When | Suite | Wall-clock cap |
|----------|------|-------|----------------|
| `engine/templates/ci/github-pr.yml`      | every PR touching `chart/**` or `chart-test/**` | `pr-subset`    | 20 min |
| `engine/templates/ci/github-nightly.yml` | nightly cron + manual dispatch                  | `nightly-full` | 90 min |

## Before you start

Your chart repository must contain these items:

- `helm-testgrid-matrix.yaml` at the repository root.
- A local scenario for each [suite filter](spec.md#suite-selection).
  By default, the PR suite selects `pr-subset`. The `nightly-full` suite
  selects scenarios that carry the `nightly` tag. One scenario can carry
  both tags.
- A chart at the path specified by each scenario.

To scaffold the config and a minimal scenario for an existing chart, run
`helm-testgrid-matrix init` in the repository root.

The nightly template checks out the `main` branch. If your default branch has another name,
change `ref: main` in `github-nightly.yml`. The PR template runs on any pull request that changes `chart/**` or `chart-test/**`.
If your chart or test inputs live elsewhere, add their paths to the
`paths` list in `github-pr.yml`.

If you only need a one-time answer for your chart, use the single-command `check` path.
See [byo-chart-check.md](byo-chart-check.md).

## Wiring it up

1. Pin the engine: until the first release ships (bead
   `chart-test-swarm-ayf.1`), set `ENGINE_REF` to a full commit SHA of the
   engine repo or your mirror (`git ls-remote <engine-repo> main`). Once
   releases exist, pin the published tag. See the [release process](../RELEASING.md).
2. Copy both templates into your chart repo's `.github/workflows/`.
3. Edit `ENGINE_REPO` to point at your fork / mirror, and `ENGINE_REF` to the
   SHA from step 1. The shipped `REPLACE_WITH_ENGINE_COMMIT_SHA` placeholder
   fails the engine checkout until you do.
4. Make sure the items in [Before you start](#before-you-start) exist
   in your chart repo (see `scenario-authoring.md`).
5. Commit + open a PR — the `pr-subset` workflow exercises itself.

## How the CI runner differs from local

`make swarm` writes briefs for agents. The templates instead run
`dispatch-swarm.sh --run`. The dispatcher executes local scenarios
sequentially and writes results under `$REPORTS_DIR/$RUN_ID/`. The
templates install kind and exclude cloud providers by default. They then
call `aggregate.sh` in the same step to [gate the job](#when-to-fail-the-ci-job).

## Job summary

Each template has a `Job summary` step that runs even when an earlier step fails.
It writes one table row for each scenario `result.yaml` to the job summary page.
Columns are scenario id, status, fail stage, and the first line of the failure message.
If the engine wrote no `result.yaml`, the summary says so. The step never changes the job result.

## Publishing the dashboard

On success, `github-nightly.yml` publishes the generated dashboard to the
`gh-pages` branch with `keep_files: true`. With Pages configured for that
branch, a published run is available at
`https://<org>.github.io/<repo>/<run-id>/`. The run ID includes the `run-` prefix.
The report upload step also runs after failure.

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

Keep credentials out of scenarios and fixtures, including values files
that CI generates. The runner copies `product.values` into the artifact
bundle. The dashboard can publish these files with the run.

Use `product.set` for non-secret overrides such as image tags. If the chart
can reference an existing Secret, supply only its name. Check the reports
before you enable publication.

## When to fail the CI job

`aggregate.sh` enforces the [strict exit contract](spec.md#strict-ci-exit-contract).
It writes the CSV and lessons, attempts a dashboard refresh and exits 1
for unexpected failing rows. Both templates propagate that exit code.
Summary and artifact steps still run after a failure.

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
- `AUTHORED` on a `gke`, `eks` or `aks` scenario. Dispatch records these
  without a cluster only when explicitly included with `--include-cloud-native`.

`dispatch-swarm.sh --run` can exit 0 when scenarios fail. If a runner leaves
no result, dispatch counts a failure in its run summary. Aggregation reads
the individual results and the snapshot. It reports that missing result
as `UNTESTED`.

With `--profile`, dispatch enables the addons that the matched scenarios need.
It reads the shared Helm releases in each scenario's `cluster.preinstall`, maps
each one to the addon that deploys it, and adds those addons before the
cluster starts. It prints `derived addons for profile <name>: +a,+b (from N
scenarios)` on stderr. Scenarios labelled `unsupported_under_profile` add
nothing. An explicit `-name` in `--addons` wins. A release that no addon
deploys still fails at the profile gate. Use `--no-derive-addons` to select
only the preset and `--addons`.

To exempt a transitional scenario you haven't fixed yet, tag it `expected-fail`
in its scenario YAML:

```yaml
tags: [pr-subset, expected-fail]
```

The row remains visible. The exemption applies to the whole scenario ID,
including missing results. Remove the tag after the fix. Use the tag even
though the aggregator can also read `expected: fail` from a snapshot.
The scenario schema rejects that field and dispatch does not copy it.

Two environment switches on the aggregate step relax the gate:

- `CTS_AGGREGATE_STRICT=0` makes scenario statuses report-only. An
  unparseable `scenarios-snapshot.yaml` still makes `aggregate.sh` exit 1.
  A malformed `result.yaml` still gives a `FAIL` row with
  `fail_stage: result-parse`, but the step exits 0. With strict mode on,
  that row gives exit 1. Other workflow steps can still fail the job.
- `CTS_AGGREGATE_STRICT_UNTESTED=0`: for a deliberate subset rerun. `UNTESTED`
  scenarios are still listed but do not fail the job.
