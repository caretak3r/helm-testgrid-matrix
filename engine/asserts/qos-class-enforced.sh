#!/usr/bin/env bash
# DEPTH: L2
# Example: {type: qos-class-enforced, namespace: test, qos_class: Guaranteed}
# Inspect the admitted Pods. A LimitRange can change resources after rendering.
set -euo pipefail

# shellcheck source=./lib/assert-helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert-helpers.sh"

fail() {
  echo "FAIL: $*" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
}

[[ -n ${KUBE_CONTEXT:-} ]] || fail "set KUBE_CONTEXT to the test cluster"
[[ $2 =~ ^[0-9]+$ ]] || fail "invalid assertion index"
config=$(yq -o=json ".asserts[$2]" "$1") || fail "cannot read assertion"
RELEASE=${RELEASE:-$(yq -e '.product.release' "$1")}
ns=$(jq -er '.namespace' <<< "$config") || fail "namespace is required"
[[ $ns =~ ^[a-z0-9][a-z0-9-]*$ && $ns == "${NAMESPACE:-$(yq '.product.namespace' "$1")}" &&
   $RELEASE =~ ^[a-z0-9][a-z0-9.-]*$ ]] || fail "invalid release or namespace"
expected=$(jq -er '.qos_class' <<< "$config") || fail "qos_class is required"
case "$expected" in
  Guaranteed|Burstable|BestEffort) ;;
  *) fail "expected qos_class Guaranteed, Burstable or BestEffort" ;;
esac

pods=$(kubectl --context "$KUBE_CONTEXT" -n "$ns" get pods -l "$(selector_for_release)" -o json) ||
  fail "cannot read Pods for release $RELEASE in $ns"

detail=$(jq -ecs --arg ns "$ns" --arg release "$RELEASE" --arg expected "$expected" '
  # Kubernetes can serialize equal quantities in different units (128Mi vs 134217728).
  def amount:
    (tostring | capture("^(?<n>[0-9]+(?:\\.[0-9]+)?)(?<u>[a-zA-Z]*|[eE][+-]?[0-9]+)$") // {}) |
    if .n == null then null
    elif .u == "" or (.u | test("^[eE][+-]?[0-9]+$")) then (.n + .u | tonumber)
    elif .u | endswith("i") then
      .u as $unit | (["Ki","Mi","Gi","Ti","Pi","Ei"] | index($unit)) as $power |
      if $power != null then (.n | tonumber) * pow(1024; $power+1) else null end
    else
      .u as $unit | {n:-9,u:-6,m:-3,k:3,M:6,G:9,T:12,P:15,E:18}[$unit] as $exp |
      if $exp != null then (.n + "e" + ($exp | tostring) | tonumber) else null end
    end;
  def guaranteed:
    .resources as $r | all("cpu","memory"; . as $key |
      ($r.requests[$key] | amount) as $request |
      $request > 0 and $request == ($r.limits[$key] | amount));
  if length != 1 or (.[0].items | type) != "array" then error("invalid Pod list") end |
  .[0].items | map(select(.metadata.deletionTimestamp == null and
    .status.phase != "Succeeded" and .status.phase != "Failed")) |
  if length == 0 then error("no active release Pods") end |
  map(.metadata.name as $pod |
    if ($pod | type) != "string" or $pod == "" or .metadata.namespace != $ns or
       .metadata.labels["app.kubernetes.io/instance"] != $release then
      error("Pod \($pod) outside release \($ns)/\($release)")
    elif .status.qosClass != $expected then
      error("Pod \($pod) expected \($expected), got \(.status.qosClass // "no qosClass")")
    elif (.spec.containers | type) != "array" or (.spec.containers | length) == 0 then
      error("Pod \($pod) has no containers")
    elif $expected == "Guaranteed" then
      [.spec.containers[], .spec.initContainers[]?] |
      map(select(guaranteed | not)) |
      if length > 0 then error("Pod \($pod) container \(.[0].name) needs equal positive CPU and memory requests and limits") end
    end | $pod) |
  {qos_class:$expected,pods:.}' <<< "$pods") || fail "QoS check failed for $ns/$RELEASE"

echo "ASSERTION_DETAIL: $detail"
echo "ASSERTION_RESULT: PASS"
