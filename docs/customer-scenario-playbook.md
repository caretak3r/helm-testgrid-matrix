# Customer-scenario playbook

The point of helm-testgrid-matrix: when a customer hits something we never
tested, we codify their environment as a scenario, and never regress on
it again.

## The flow

```
customer issue          codify scenario          first nightly         fix lands         locked in
─────────────►  reproduce  ─────────────►  scenario FAILS  ─────►  scenario PASSES  ───►  promoted
                  locally     chart-test/                                                  to pr-subset
                              scenarios/
                              customer-X.yaml
```

## Step-by-step

### 1. Capture the customer's cluster shape

From the issue / support ticket, extract:

- **Cloud / distribution**: EKS / GKE / AKS / vanilla / OpenShift
- **K8s version** from the server section of `kubectl version -o yaml`
- **Preinstalled addons** that interact with our chart:
  - cert-manager (CRDs + issuers)
  - istio / linkerd (sidecar injection on/off, namespace label)
  - gatekeeper (which constraint templates are active)
  - ingress controllers (nginx / istio-gw / traefik / cloud LB)
  - storage classes (default StorageClass + RWO/RWX support)
  - network policies (default-deny baselines)
- **Their values overrides** to our chart (sanitize secrets)

### 2. Reproduce locally

Run these commands from your chart repo. `ENGINE` is your
helm-testgrid-matrix checkout. If the repo has no `chart-test/` yet, run
`helm-testgrid-matrix init` first. See [project-config.md](project-config.md).

Choose a new file name. Set the scenario ID to a lowercase identifier
such as `customer-x-123`. Fill in the chart, cluster and assertions.
Remove `preinstall` if the scenario needs no prerequisites.

```bash
scenario=chart-test/scenarios/customer-x-123.yaml
cp -n "$ENGINE/engine/templates/_scenario-template.yaml" "$scenario"
$EDITOR "$scenario"
bash "$ENGINE/engine/scripts/run-scenario.sh" "$scenario"
```

Don't fix it yet. The goal of step 2 is to PROVE we have a regression
test that catches the customer's bug.

### 3. Land the scenario (failing)

Open a PR with just the scenario YAML. Tag the scenario
`[nightly, customer-replica, expected-fail]`. Link the customer ticket in
the PR.

The strict aggregate gate stays green for an `expected-fail` scenario. The
dashboard shows the failure until a fix lands. See
[ci-integration.md](ci-integration.md) for the tag rules.

### 4. Fix and watch it flip

Land the fix in a separate PR. In the same PR, remove `expected-fail` from
the scenario tags. The scenario then becomes a hard gate. The nightly run
flips it from FAIL to PASS, and the dashboard rollup updates.

### 5. Promote to PR subset (optional)

If the failure mode would have been catchable by a fast pre-merge check,
promote the scenario:

```yaml
# chart-test/scenarios/customer-x-123.yaml
tags: [pr-subset, nightly, customer-replica]    # was [nightly, customer-replica]
```

The scenario now gates PRs that match the [workflow paths](ci-integration.md#before-you-start).

## Anti-patterns

- **Don't fix without a failing scenario first.** If you can't reproduce
  the customer's issue in a scenario, you don't actually know what
  you're fixing.
- **Don't delete a scenario after the fix.** It's a regression test.
  Keep both `nightly` and `customer-replica` for the default suites.
- **Don't sanitize the customer's setup down to nothing.** If they have
  cert-manager + istio + a weird storage class — model all three. The
  combination is what broke.
- **Keep secrets out of scenarios and fixtures.** The runner
  [copies inputs into reports](ci-integration.md#secrets).
