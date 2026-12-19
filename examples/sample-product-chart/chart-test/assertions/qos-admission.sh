#!/usr/bin/env bash
# Exercise the namespace policies with server dry runs. Do not use a quota slot.
set -euo pipefail
: "${KUBE_CONTEXT:?}" "${NAMESPACE:?}" "${ASSERT_NAME:?}"

fail() { echo "FAIL: $*" >&2; exit 1; }

probe() {
  jq -n --arg cpu "${1:-}" '
    {apiVersion:"v1",kind:"Pod",metadata:{generateName:"qos-probe-"},
     spec:{restartPolicy:"Never",containers:[{name:"probe",image:"busybox:1.36"}]}} |
    if $cpu != "" then
      {cpu:$cpu,memory:"64Mi"} as $r |
      .spec.containers[0].resources={requests:$r,limits:$r}
    end' |
    kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" create --dry-run=server -f - -o json
}

expect_denial() {
  local message
  if message=$(probe "$1" 2>&1); then
    fail "admitted a Pod that should violate $2"
  fi
  [[ $message == *"(Forbidden)"*"$2"* ]] || fail "expected $2, got $message"
}

case "$ASSERT_NAME" in
  compute-admission)
    # A second defaulted Pod fits exactly. The two negative probes each
    # violate one rule. The first is too small, the second exceeds total CPU.
    probe | jq -e '.spec.containers[0].resources |
      .requests.cpu=="50m" and .requests.memory=="64Mi" and
      .limits.cpu=="100m" and .limits.memory=="128Mi"' >/dev/null ||
      fail "expected admission with the LimitRange defaults"
    expect_denial 10m "minimum cpu usage per Container is 25m"
    expect_denial 150m "exceeded quota: compute-budget, requested: limits.cpu="
    ;;
  best-effort-admission)
    # The release uses the only BestEffort slot. A Pod with resources still fits.
    probe 50m | jq -e '.spec.containers[0].resources.requests.cpu=="50m"' >/dev/null ||
      fail "expected admission outside the BestEffort scope"
    expect_denial "" "exceeded quota: best-effort-budget, requested: pods=1"
    ;;
  *) fail "unknown admission check $ASSERT_NAME" ;;
esac

echo "PASS: verified $ASSERT_NAME in $NAMESPACE"
echo "ASSERTION_DEPTH: L3"
