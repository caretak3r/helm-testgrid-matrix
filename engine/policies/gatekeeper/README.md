# Gatekeeper policy pack

This pack targets **Gatekeeper v3.17.x**. The [engine defaults](../../defaults/versions.yaml#L60-L63)
pin the `gatekeeper` Helm chart to 3.17.0. [Chart 3.17.0](https://open-policy-agent.github.io/gatekeeper/charts/index.yaml)
ships Gatekeeper v3.17.0. The `gator` CLI must use the same minor version
as the controller (v3.17.x).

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

## Templates and constraints

Each `ConstraintTemplate` defines a check. Only a constraint sets
`spec.enforcementAction`. The last column shows the action of the bundled
constraints that use each template.

| Template file | Constraint kind | Check | Constraint action |
| --- | --- | --- | --- |
| `templates/k8spspprivilegedcontainer.yaml` | `K8sPSPPrivilegedContainer` | Detect privileged containers. | `deny` |
| `templates/k8spspcapabilities.yaml` | `K8sPSPCapabilities` | Check allowed additions and required drops of Linux capabilities. | `deny` |
| `templates/k8spspallowedusers.yaml` | `K8sPSPAllowedUsers` | Check Pod and container settings for non-root execution. | `deny` |
| `templates/k8spspreadonlyrootfilesystem.yaml` | `K8sPSPReadOnlyRootFilesystem` | Require a read-only root filesystem. | `deny` |
| `templates/k8scontainerlimits.yaml` | `K8sContainerLimits` | Check for CPU and memory limits. | `deny` |
| `templates/k8srequiredprobes.yaml` | `K8sRequiredProbes` | Check each required probe for an allowed handler. | `deny` |
| `templates/k8sallowedrepos.yaml` | `K8sAllowedRepos` | Match image names against approved repository prefixes. | `deny` |
| `templates/k8sblocknodeport.yaml` | `K8sBlockNodePort` | Detect Services of type `NodePort`. | `deny` |

| File | Constraint name | Requirement | `enforcementAction` |
| --- | --- | --- | --- |
| `pss-baseline.yaml` | `baseline-no-privileged` | No container can set `privileged: true`. | `deny` |
| `pss-baseline.yaml` | `baseline-capabilities` | Add only capabilities on the Baseline list. | `deny` |
| `pss-restricted.yaml` | `restricted-no-privileged` | No container can set `privileged: true`. | `deny` |
| `pss-restricted.yaml` | `restricted-capabilities` | Drop `ALL` capabilities. Add back only `NET_BIND_SERVICE` if needed. | `deny` |
| `pss-restricted.yaml` | `restricted-non-root` | Set or inherit `runAsNonRoot: true`. Never set `runAsUser: 0` or `runAsNonRoot: false`. | `deny` |
| `best-practices.yaml` | `require-read-only-root` | Set `readOnlyRootFilesystem: true`. | `deny` |
| `best-practices.yaml` | `require-cpu-memory-limits` | Set both CPU and memory limits for regular and init containers. | `deny` |
| `best-practices.yaml` | `require-health-probes` | Give each regular container readiness and liveness probes with `exec`, `grpc`, `httpGet` or `tcpSocket` handlers. | `deny` |
| `best-practices.yaml` | `require-approved-repos` | Use an image prefix from the configured repository list. | `deny` |
| `best-practices.yaml` | `block-node-port` | Use a Service type other than `NodePort`. | `deny` |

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
Review the match scope before installation.
The pack uses the same template names as the library and some sample chart
fixtures. Do not replace a template in use by another policy. These local
versions support only the parameters shown in their schemas.

Set `PACK` to this directory. Run the following commands in Bash with
`yq` v4 and a `kubectl` client that supports `wait --for=create`.
For Restricted, change `PROFILE` to `pss-restricted` before you run the commands.
Wait for Gatekeeper to create each constraint CRD and for Kubernetes to
establish it before you apply the selected profile.

```bash
set -euo pipefail
PROFILE=pss-baseline
helm repo add gatekeeper https://open-policy-agent.github.io/gatekeeper/charts
helm install gatekeeper gatekeeper/gatekeeper --namespace gatekeeper-system --create-namespace --version 3.17.0
kubectl rollout status deployment/gatekeeper-controller-manager --namespace gatekeeper-system --timeout=180s
kubectl apply -f "$PACK/templates/"
for template in "$PACK"/templates/*.yaml; do
  name=$(yq -er '.metadata.name' "$template")
  crd="crd/$name.constraints.gatekeeper.sh"
  kubectl wait --for=create "$crd" --timeout=90s
  kubectl wait --for=condition=Established "$crd" --timeout=90s
done
kubectl apply -f "$PACK/$PROFILE.yaml"
```

To enable all five optional checks, review the repository prefixes first.
Then apply the best-practice constraints.

```bash
kubectl apply -f "$PACK/best-practices.yaml"
```

Use server-side dry runs with compliant and violating resources to verify
admission. Remove the old profile before switching to a less restrictive one.
