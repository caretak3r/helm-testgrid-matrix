# Feasibility discipline

Use these rules for each chart and integration. A scan selects candidates.
Phase 6 decides whether the chart can support a test. Only a run can show
that the integration works.

## Rules

1. **Cite the chart profile.** Match each primer check to a field and its
   observed value. Verify the relevant template and values path. A profile
   can list a resource that the chart disables by default. On **IMPOSSIBLE**,
   stop this item before generation or cluster use. A substitute resource
   would test a different chart.
2. **Review the full diff before writing.** Show it and get the user's
   choice in interactive mode. With `--yes` or `CTS_NON_INTERACTIVE=1`,
   review it and record the requested mode. This protects existing work.
   Write-only and dry-run modes must skip cluster operations.
3. **Keep the chart defaults intact.** Never edit the chart's `values.yaml`.
   Put overrides in `chart-test/fixtures/` so normal installs keep their
   original behavior.
4. **Make Helm tests opt-in.** Gate the entire hook on
   `{{- if (default dict .Values.chartTestSwarm).enabled }}`. In a batch,
   also match `chartTestSwarm.testID` to the current item. Otherwise one
   scenario can run another scenario's tests.
5. **Check prerequisites before cluster work.** Verify the Docker daemon
   and the `kind`, `kubectl`, `helm`, `yq`, and `jq` commands. Stop at the
   first failure and report the remedy. A missing tool cannot establish a
   chart failure.
6. **Require evidence for each result.** Report PASS only if this run's
   `result.yaml` shows PASS and the checks prove each required behavior.
   For FAIL, give the failing check, logs and a command to reproduce it.
   An exit code alone cannot show which behavior the test exercised.
7. **Plan cleanup and record lessons.** Choose cluster retention before
   the run. Record what failed and what helped after each run. This keeps
   evidence available for diagnosis without leaving unwanted clusters.

## Verdict algorithm

Use the JSON profile that `scripts/introspect-chart.sh` produced in
[Phase 5](workflow.md#phase-5--introspect-chart). Check every **Required:**
and **Soft:** item against the original chart.
Record the primer requirement, profile field, observed value and supporting
template or values path for each decision.

| Evidence | Phase 6 verdict | Action |
|---|---|---|
| Any required check fails | **IMPOSSIBLE** | Report each failed check and the smallest chart change that would unblock it. Generate nothing and use no cluster for this item. |
| All required checks pass and any soft check fails | **POSSIBLE-WITH-CAVEATS** | List each failed soft check and its effect. Proceed with those limits. |
| All required and soft checks pass | **POSSIBLE** | Proceed to plan the test. |

If the recipe, values path or proof is unresolved, report the missing
evidence and stop that item. Record `BLOCKED` in a batch. This leaves the
feasibility question open. Continue with the next batch item.

For example, `kinds` can include `Ingress` while `ingress.enabled` is false.
Trace the switch in the template. Render with the override and verify that
the Ingress points to the chart's Service. A top-level `ingress` key alone
does not establish that connection.

## Primer contract

Every new primer must include both **Required:** and **Soft:** sections.
Supply the installation steps, values and proof with the checklist.

- **Required:** Include at least one testable condition. Name the profile
  field, the expected value and why the integration needs it. For example,
  a route to an application Service requires `Service` in `kinds`. Identify
  the template that renders the backend.
- **Soft:** List optional conditions and the effect of each failure.
  Write “None” if there are no optional checks. A soft failure must still
  permit a meaningful test.
- **Cluster preinstall:** List prerequisites in installation order. For
  each Helm entry, specify `chart`, `release`, `namespace`, `wait` and
  `wait_timeout`. Use `pods-ready`, `helm-deployed` or `none` for `wait`.
  Give a duration such as `5m` for `wait_timeout`. Explain how to check
  readiness if you use `none`. Raw manifests take a `path` instead of Helm
  wait fields. If no installation is needed, say so.
- **Values and proof:** Show how to enable the feature, what the chart
  must render and which assertion proves the expected behavior. For a
  traffic test, give the request and expected response. Pod readiness
  alone cannot prove routing.

For existing primers without explicit checklists, follow
[Phase 4](workflow.md#phase-4--load-integration-primer-actionnew-only).
Derive checks from the documented prerequisites and assertions. Cite
the section that supports each check.

## Integration with the engine

For a single run, set the retention flags before you start the runner.

| Outcome | Default | To change it |
|---|---|---|
| Success | `KEEP_CLUSTER=1` retains the cluster. | Set `KEEP_CLUSTER=0` to remove it. |
| Failure or interruption | `KEEP_ON_FAILURE=0` removes the cluster. | Set `KEEP_ON_FAILURE=1` to retain it for diagnosis. |

`KEEP_CLUSTER=1` alone does not preserve a failed run. If you retain a
cluster, report its actual context and namespace. In a [batch](batch-workflow.md),
set both flags to `0`. Verify cleanup of each item's own resources before
the next item.

Use the report directory printed by the runner for this scenario. After
each attempted live run, append an entry to `$REPORT_DIR/lessons-learned.yaml`.
Record the observed behavior, evidence and any workaround. If the same
pitfall occurs in three or more runs across different charts, add it to
the integration primer so the next author can check for it.
