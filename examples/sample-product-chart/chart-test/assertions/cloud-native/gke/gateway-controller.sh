#!/usr/bin/env bash
# AUTHORED ONLY. Inspect controller status after reconciliation.
set -euo pipefail

kctl=(kubectl --context "${KUBE_CONTEXT:?}" -n "${NAMESPACE:?}" get)
if ! "${kctl[@]}" gateway sample-gateway -o json | jq -e '
  any(.status.addresses[]?; .value | length > 0) and
  any(.status.conditions[]?; .type == "Programmed" and .status == "True")
' >/dev/null; then
  echo "FAIL: sample-gateway needs an address and Programmed=True" >&2
  exit 1
fi

if ! neg=$("${kctl[@]}" service "${RELEASE:?}" -o json | jq -er '
  .metadata.annotations["cloud.google.com/neg-status"] | fromjson |
  .network_endpoint_groups["80"] | select(type == "string" and length > 0)
'); then
  echo "FAIL: no NEG for Service $RELEASE port 80" >&2
  exit 1
fi

# A True gate can also mean timeout or no health check. Require positive
# feedback for this NEG, since LoadBalancerNegReady alone can mean no NEG.
# One reason-only case is accepted: for a Pod on a node in a non-default
# subnet the controller sets the gate True without naming a NEG (ingress-gce
# pkg/neg/readiness/reflector.go:249-250). Match only that exact message.
if ! "${kctl[@]}" pods -l "app=$RELEASE" -o json | jq -e --arg neg "$neg" '
  "cloud.google.com/load-balancer-neg-ready" as $gate |
  .items | type == "array" and length > 0 and all(.[];
    any(.spec.readinessGates[]?; .conditionType == $gate) and
    any(.status.conditions[]?; .type == "Ready" and .status == "True") and
    any(.status.conditions[]?; .type == $gate and .status == "True" and
      .reason == "LoadBalancerNegReady" and
      (any((.message // "") | scan("[a-zA-Z0-9_-]+"); . == $neg) or
       (.message // "" | startswith("Pod belongs to a node in non-default subnet.")))))
' >/dev/null; then
  echo "FAIL: expected Ready Pods with health feedback for NEG $neg" >&2
  exit 1
fi
echo "ASSERTION_DEPTH: L1"
