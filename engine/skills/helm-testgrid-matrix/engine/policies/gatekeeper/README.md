# Gatekeeper policy pack

These templates adapt eight [Gatekeeper Library](https://open-policy-agent.github.io/gatekeeper-library/website/)
checks for Linux workloads. They inspect Pods and the Pod templates in
Deployments, StatefulSets, DaemonSets, ReplicaSets, ReplicationControllers,
Jobs and CronJobs. The NodePort check inspects Services.

Select one profile. Each covers a subset of the
[Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/).
A pass does not establish full compliance.

| Selection | Checks |
| --- | --- |
| Baseline | Deny privileged containers. Limit added capabilities to the Baseline list. |
| Restricted | Deny privileged containers. Require non-root execution and a drop of `ALL` capabilities. Permit only `NET_BIND_SERVICE` as an addition. |
| Best practices (optional) | Require read-only root filesystems, CPU and memory limits, readiness and liveness probes, and approved image prefixes. Deny NodePort Services. |

Security contexts and image checks include init and ephemeral containers.
Limit checks include init containers. Probe checks apply to regular containers.
Set the repository prefixes for your chart. Include the registry and a trailing
slash. The sample list accepts `public.ecr.aws/` and `docker.io/library/`.
Use fully qualified image names.

## Scan a rendered chart

In Bash, set `PACK` to this directory, `CHART` to the chart directory and
`WORK` to an empty private directory. Use `pss-restricted` for Restricted.
Omit the best-practice argument to test the profile alone.

```bash
set -euo pipefail
PROFILE=pss-baseline
helm template sample "$CHART" --namespace sample > "$WORK/rendered.yaml"
gator test -f "$PACK/templates" -f "$PACK/$PROFILE.yaml" \
  -f "$PACK/best-practices.yaml" -f "$WORK/rendered.yaml" --output=json
```

[Gator](https://open-policy-agent.github.io/gatekeeper/website/docs/v3.17.x/gator/)
matches the constraints to the rendered objects. For [Conftest](https://www.conftest.dev/),
extract the Rego and supply the matching objects and constraint parameters.
Raw Helm output lacks the Gatekeeper review fields.

The following example tests the image rule with `yq` v4 and `jq`. For another
rule, select its constraint kind and the file that contains it. The example
supports this pack's API group and kind matches only.

```bash
set -euo pipefail
kind=K8sAllowedRepos
constraints="$PACK/best-practices.yaml"
name=$(printf '%s' "$kind" | tr '[:upper:]' '[:lower:]')
mkdir -p "$WORK/policy"
yq -er '.spec.targets[0].rego' "$PACK/templates/$name.yaml" > "$WORK/policy/$name.rego"
rule=$(yq -o=json '.' "$constraints" | jq -ce --arg kind "$kind" 'select(.kind == $kind).spec')
yq -o=json '.' "$WORK/rendered.yaml" | jq -r --argjson rule "$rule" '
  select(.kind) | . as $obj |
  (.apiVersion | split("/") | if length == 1 then "" else .[0] end) as $group |
  select(any($rule.match.kinds[];
    (.apiGroups | index($group)) != null and (.kinds | index($obj.kind)) != null)) |
  "---", ({review: {object: $obj}, parameters: ($rule.parameters // {})} | tojson)
' > "$WORK/reviews.yaml"
test -s "$WORK/reviews.yaml"
conftest test --rego-version v0 --namespace "$name" --policy "$WORK/policy" "$WORK/reviews.yaml"
```

## Admission

Use an isolated test cluster. These constraints use `deny` across namespaces.
Review the match scope before installation. Install the templates first.
Wait for Gatekeeper to reconcile each template and establish its constraint
CRD. Then apply one profile and any selected best-practice constraints.
Use server-side dry runs with compliant and violating resources to verify
admission. Remove the old profile before switching to a less restrictive one.

The pack uses the same template names as the library and some sample chart
fixtures. Do not replace a template in use by another policy. These local
versions support only the parameters shown in their schemas.
