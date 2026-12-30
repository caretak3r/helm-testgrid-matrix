#!/usr/bin/env bash
# DEPTH: L3
# Example: {type: servicemonitor-scraped, namespace: test, servicemonitor: web,
#           prometheus_namespace: monitoring, prometheus_service: kps-prometheus}
# Proves a ServiceMonitor works end to end. First its selector must match a Service
# (labels, and the namespaces from namespaceSelector) and each endpoint `port` name
# must exist on a matched Service. Then Prometheus must list active targets in the
# scrape pool serviceMonitor/<namespace>/<servicemonitor>/ and every one must be
# health "up". A selector that matches nothing, a wrong port name, and a
# ServiceMonitor that Prometheus does not select each fail with their own message.
# Optional: prometheus_port (default 9090), min_targets (default 1),
# timeout (default 300, seconds to wait for Prometheus to discover and scrape).
set -euo pipefail

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

cleanup() {
  local rc=$?
  if (( rc != 0 )); then echo "ASSERTION_RESULT: FAIL"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

[[ -n ${KUBE_CONTEXT:-} ]] || fail "set KUBE_CONTEXT to the test cluster"
[[ $2 =~ ^[0-9]+$ ]] || fail "invalid assertion index"
config=$(yq -o=json ".asserts[$2]" "$1")
ns=$(jq -er '.namespace' <<< "$config") || fail "namespace is required"
sm=$(jq -er '.servicemonitor' <<< "$config") || fail "servicemonitor is required"
pns=$(jq -er '.prometheus_namespace' <<< "$config") || fail "prometheus_namespace is required"
psvc=$(jq -er '.prometheus_service' <<< "$config") || fail "prometheus_service is required"
pport=$(jq -er '.prometheus_port // 9090' <<< "$config")
min_targets=$(jq -er '.min_targets // 1' <<< "$config")
timeout_s=$(jq -er '.timeout // 300' <<< "$config")
[[ $ns =~ ^[a-z0-9][a-z0-9-]*$ && $ns == "${NAMESPACE:-$(yq '.product.namespace' "$1")}" &&
   $pns =~ ^[a-z0-9][a-z0-9-]*$ && $sm =~ ^[a-z0-9][a-z0-9.-]*$ && $psvc =~ ^[a-z0-9][a-z0-9.-]*$ &&
   $pport =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "invalid namespace, name or port"
[[ $min_targets =~ ^[1-9][0-9]*$ && $timeout_s =~ ^[1-9][0-9]*$ ]] || fail "min_targets and timeout must be positive integers"
kube=(kubectl --context "$KUBE_CONTEXT" --request-timeout=15s)

smj=$("${kube[@]}" -n "$ns" get servicemonitors.monitoring.coreos.com "$sm" -o json 2>&1) ||
  fail "cannot read ServiceMonitor $ns/$sm: ${smj:0:200}"

# Same matching the operator does: matchLabels and matchExpressions as one selector.
selector=$(jq -r '.spec.selector // {} | [
    (.matchLabels // {} | to_entries[] | "\(.key)=\(.value)"),
    (.matchExpressions // [] | .[] |
      if .operator == "In" then "\(.key) in (\(.values | join(",")))"
      elif .operator == "NotIn" then "\(.key) notin (\(.values | join(",")))"
      elif .operator == "Exists" then .key
      else "!\(.key)" end)
  ] | join(",")' <<< "$smj")

# Services that match the selector in one scope; scope is `-n <ns>` or `--all-namespaces`.
services_in() {
  "${kube[@]}" get services "$@" ${selector:+-l "$selector"} -o json | jq -c '.items'
}
if jq -e '.spec.namespaceSelector.any == true' <<< "$smj" >/dev/null; then
  scope_text="all namespaces"
  matched=$(services_in --all-namespaces)
else
  nss=()
  while IFS= read -r n; do nss+=("$n"); done < <(jq -r '.spec.namespaceSelector.matchNames // [] | .[]' <<< "$smj")
  (( ${#nss[@]} > 0 )) || nss=("$ns")
  scope_text="namespaces ${nss[*]}"
  matched='[]'
  for n in "${nss[@]}"; do
    matched=$(jq -c -n --argjson a "$matched" --argjson b "$(services_in -n "$n")" '$a + $b')
  done
fi
nmatch=$(jq 'length' <<< "$matched")
(( nmatch > 0 )) ||
  fail "ServiceMonitor $ns/$sm selector '${selector:-<empty>}' matches no Service in $scope_text"

nep=$(jq '.spec.endpoints // [] | length' <<< "$smj")
(( nep > 0 )) || fail "ServiceMonitor $ns/$sm has no endpoints"
while IFS='|' read -r pname tport; do
  [[ -z $tport ]] || continue
  [[ -n $pname ]] || fail "ServiceMonitor $ns/$sm has an endpoint with neither port nor targetPort"
  jq -e --arg p "$pname" 'any(.[]; any(.spec.ports[]?; .name == $p))' <<< "$matched" >/dev/null ||
    fail "ServiceMonitor $ns/$sm endpoint port '$pname' is not a port name on any matched Service ($(jq -r '[.[].metadata.name] | join(",")' <<< "$matched"))"
done < <(jq -r '.spec.endpoints[] | "\(.port // "")|\(.targetPort // "")"' <<< "$smj")

# Prometheus discovers the target after its next service-discovery refresh and scrape.
pool="serviceMonitor/$ns/$sm/"
deadline=$((SECONDS + timeout_s))
while :; do
  if reply=$("${kube[@]}" get --raw "/api/v1/namespaces/$pns/services/$psvc:$pport/proxy/api/v1/targets?state=active" 2>&1); then
    targets=$reply
  else
    targets=
  fi
  if [[ -n $targets ]]; then
    mine=$(jq -c --arg p "$pool" '[.data.activeTargets[] | select(.scrapePool | startswith($p))]' <<< "$targets") || mine='[]'
    up=$(jq '[.[] | select(.health == "up")] | length' <<< "$mine")
    total=$(jq 'length' <<< "$mine")
    (( up >= min_targets && up == total )) && break
  fi
  if (( SECONDS >= deadline )); then
    [[ -n $targets ]] || fail "Prometheus API on $pns/$psvc:$pport is unreachable: ${reply:0:300}"
    if (( total == 0 )); then
      fail "Prometheus lists no active target for ServiceMonitor $ns/$sm: its serviceMonitorSelector does not select the object, or the namespace is excluded (selector matched $nmatch Service)"
    fi
    fail "ServiceMonitor $ns/$sm has $up of $total targets up (need $min_targets and none down): $(jq -r '[.[] | select(.health != "up") | "\(.scrapeUrl) \(.health) \(.lastError)"] | join("; ")' <<< "$mine")"
  fi
  sleep 5
done

jq -nc --arg sm "$ns/$sm" --arg sel "$selector" --argjson m "$nmatch" --argjson up "$up" \
  '{servicemonitor:$sm,selector:$sel,matched_services:$m,targets_up:$up}' | sed 's/^/ASSERTION_DETAIL: /'
echo "ASSERTION_RESULT: PASS"
