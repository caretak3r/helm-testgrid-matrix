#!/usr/bin/env bash
# DEPTH: L1
# Guard: no HorizontalPodAutoscaler and VerticalPodAutoscaler may act on the same
# resource (cpu or memory) of the same workload. The HPA scales on the ratio
# of use to request, and an acting VPA changes that request, so the two
# fight. A KEDA ScaledObject creates an HPA, so a KEDA cpu or memory trigger is
# caught too. A VPA with updateMode Off only recommends and never conflicts.
# Example: {type: hpa-vpa-conflict, namespace: sample, require_hpa: true}
#   require_hpa  true: FAIL when the namespace has no HPA, so the check cannot
#                pass without comparing anything (default false).
# A namespace with no VPA always FAILs: there is nothing to guard.
# shortcut: the controlled resources of all container policies are merged, not
# matched per container; split the check per container when a VPA names several.
set -euo pipefail

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

trap 'rc=$?; if (( rc != 0 )); then echo "ASSERTION_RESULT: FAIL"; fi' EXIT
trap 'exit 1' HUP INT TERM

[[ -n ${KUBE_CONTEXT:-} ]] || fail "set KUBE_CONTEXT to the test cluster"
[[ ${2:-} =~ ^[0-9]+$ ]] || fail "invalid assertion index"
config=$(yq -o=json ".asserts[$2]" "$1")
ns=$(jq -er '.namespace' <<< "$config") || fail "namespace is required"
[[ $ns =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "invalid namespace"
require_hpa=$(jq -r '.require_hpa // false' <<< "$config")
[[ $require_hpa == true || $require_hpa == false ]] || fail "require_hpa must be true or false"

api() { kubectl --context "$KUBE_CONTEXT" -n "$ns" --request-timeout=15s "$@"; }
vpas=$(api get verticalpodautoscalers.autoscaling.k8s.io -o json) \
  || fail "cannot read VerticalPodAutoscalers: is the VPA CRD installed?"
hpas=$(api get horizontalpodautoscalers.autoscaling -o json) || fail "cannot read HorizontalPodAutoscalers"

vpa_count=$(jq '.items | length' <<< "$vpas")
hpa_count=$(jq '.items | length' <<< "$hpas")
(( vpa_count > 0 )) || fail "no VerticalPodAutoscaler in namespace $ns: nothing to guard"
[[ $require_hpa == false ]] || (( hpa_count > 0 )) || fail "no HorizontalPodAutoscaler in namespace $ns: nothing to compare"

conflicts=$(jq -r --argjson hpas "$hpas" '
  def vpa_resources:
    [.spec.resourcePolicy.containerPolicies[]? | select((.mode // "Auto") != "Off")
      | (.controlledResources // ["cpu", "memory"])[]] as $r
    | if (.spec.resourcePolicy.containerPolicies // []) | length == 0 then ["cpu", "memory"] else $r end;
  def hpa_resources:
    [.spec.metrics[]? | select(.type == "Resource" or .type == "ContainerResource")
      | (.resource // .containerResource).name];
  .items[]
  | select((.spec.updatePolicy.updateMode // "Auto") != "Off")
  | . as $v
  | ($v | vpa_resources) as $vr
  | $hpas.items[]
  | select(.spec.scaleTargetRef.kind == $v.spec.targetRef.kind and .spec.scaleTargetRef.name == $v.spec.targetRef.name)
  | . as $h
  | ($h | hpa_resources | map(select(. as $x | $vr | index($x)))) as $shared
  | select($shared | length > 0)
  | "VerticalPodAutoscaler \($v.metadata.name) (updateMode \($v.spec.updatePolicy.updateMode // "Auto")) and HorizontalPodAutoscaler \($h.metadata.name) both act on \($shared | unique | join(", ")) of \($v.spec.targetRef.kind)/\($v.spec.targetRef.name)"
' <<< "$vpas")

if [[ -n $conflicts ]]; then
  while IFS= read -r line; do echo "FAIL: $line" >&2; done <<< "$conflicts"
  fail "set the VPA updateMode to Off, limit its controlledResources to a resource the HPA does not scale on, or scale the HPA on a custom or external metric"
fi

echo "PASS: $vpa_count VerticalPodAutoscaler(s) and $hpa_count HorizontalPodAutoscaler(s) in $ns share no cpu or memory target"
echo "ASSERTION_RESULT: PASS"
