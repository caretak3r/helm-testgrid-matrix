#!/usr/bin/env bash
# DEPTH: L3
# Example: {type: servicemonitor-scraped, namespace: test, servicemonitor: web,
#           prometheus_namespace: monitoring, prometheus_service: kps-prometheus}
# Proves a ServiceMonitor works end to end. First its selector must match a Service
# (labels, and the namespaces from namespaceSelector) and each endpoint `port` name
# must exist on a matched Service. Then the Prometheus resource behind prometheus_service
# (the Service selector label operator.prometheus.io/name) must select the ServiceMonitor
# through serviceMonitorSelector and serviceMonitorNamespaceSelector; this is read from
# Kubernetes, so an unselected ServiceMonitor fails at once. Then Prometheus must list active
# targets in the scrape pool serviceMonitor/<namespace>/<servicemonitor>/ and every one must
# be health "up". Prometheus keeps the targets of an older ServiceMonitor spec until the
# operator config reload lands (60 to 110 s). Three gates close that window:
#  1. Prometheus must have loaded a config AFTER the spec of the ServiceMonitor last
#     changed: /api/v1/status/runtimeinfo reloadConfigSuccess is true and lastConfigTime is
#     in a later whole second than the newest managedFields time of an entry that owns spec
#     fields (both give whole seconds, so that load started after the edit).
#  2. The operator must have written its config Secret (prometheus-<Prometheus name>,
#     prometheus.yaml.gz) at or after that time, and the running config (/api/v1/status/config)
#     must hold every scrape job of this ServiceMonitor exactly as that Secret has it. Every
#     value in the Secret job must equal the running one (Prometheus only adds defaults, and
#     $(SHARD) is 0); the job and its relabel lists must have the same length. An unrelated
#     reload that happens before the operator rewrites the Secret loads the OLD jobs and fails
#     here until the reload that loads the new ones.
#  3. A target counts only when its pool index, Service, port (name or targetPort), path and
#     scheme equal the CURRENT spec; each endpoint needs a target.
# The assert waits for all three, up to timeout. A selector that matches nothing, a wrong port
# name, and a ServiceMonitor that Prometheus does not select each fail with their own message.
# Limits (the first two can still give a PASS; the others fail closed):
#  - Gate 2 only checks keys the operator wrote. An edit that REMOVES an optional field (params,
#    honorLabels ...), followed by an unrelated reload before the operator rewrites the Secret,
#    is seen only by gate 1 (reload after the edit), so that reload can let it pass.
#  - The API server and Prometheus clocks must agree to about 1 s.
#  - Only the Prometheus replica behind prometheus_service is asked; a second replica can lag.
#  - An edit that does not change the generated config (the operator writes no new config, so
#    Prometheus does not reload), edit then restore within about 40 s, delete then recreate
#    of the same ServiceMonitor, or a Prometheus with more than one shard, waits for a state
#    that never comes and fails after timeout.
# Optional: prometheus_port (default 9090), min_targets (default 1),
# timeout (default 300, seconds to wait for Prometheus to reload and scrape). An edit that
# leaves no Service or no running pod for the endpoint fails after the full timeout.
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

smj=$("${kube[@]}" -n "$ns" get servicemonitors.monitoring.coreos.com "$sm" --show-managed-fields -o json 2>&1) ||
  fail "cannot read ServiceMonitor $ns/$sm: ${smj:0:200}"

# RFC 3339 text (Z or an offset, optional fraction) to whole epoch seconds, for jq. The
# fraction is dropped: a double cannot keep nanoseconds, and both sides are compared by second.
read -r -d '' epoch_def <<'JQ' || true
def epoch:
  capture("^(?<t>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\\.[0-9]+)?(?<z>Z|[+-][0-9]{2}:[0-9]{2})$") as $c
  | ($c.t + "Z" | fromdateiso8601)
    - (if $c.z == "Z" then 0
       else (($c.z[1:3] | tonumber) * 3600 + ($c.z[4:6] | tonumber) * 60) * (if $c.z[0:1] == "-" then -1 else 1 end) end);
JQ
# Time of the newest write by a manager that owns spec fields (the status write of the
# operator owns only f:status, so it does not count).
spec_time=$(jq -r "$epoch_def"'
  [.metadata.managedFields // [] | .[]
   | select((.fieldsV1 // {} | has("f:spec")) and .time)
   | .time | epoch] | max // empty' <<< "$smj") ||
  fail "cannot read managedFields of ServiceMonitor $ns/$sm"
[[ -n $spec_time ]] || fail "cannot tell when the spec of ServiceMonitor $ns/$sm last changed: no managedFields entry owns spec fields"

# Same matching the operator does: matchLabels and matchExpressions as one selector.
# Reads a label selector object on stdin, prints the `kubectl -l` string.
label_selector() {
  jq -r '. // {} | [
    (.matchLabels // {} | to_entries[] | "\(.key)=\(.value)"),
    (.matchExpressions // [] | .[] |
      if .operator == "In" then "\(.key) in (\(.values | join(",")))"
      elif .operator == "NotIn" then "\(.key) notin (\(.values | join(",")))"
      elif .operator == "Exists" then .key
      else "!\(.key)" end)
  ] | join(",")'
}
selector=$(jq -c '.spec.selector' <<< "$smj" | label_selector)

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

# The Prometheus resource must select this ServiceMonitor now. Kubernetes answers at
# once, before the operator has reloaded Prometheus.
psvcj=$("${kube[@]}" -n "$pns" get services "$psvc" -o json 2>&1) ||
  fail "cannot read Service $pns/$psvc: ${psvcj:0:200}"
prom=$(jq -r '.spec.selector["operator.prometheus.io/name"] // empty' <<< "$psvcj")
[[ -n $prom ]] || fail "Service $pns/$psvc has no operator.prometheus.io/name selector, so no Prometheus resource is known for it"
promj=$("${kube[@]}" -n "$pns" get prometheuses.monitoring.coreos.com "$prom" -o json 2>&1) ||
  fail "cannot read Prometheus $pns/$prom: ${promj:0:200}"
psel=$(jq -c '.spec.serviceMonitorSelector // empty' <<< "$promj")
[[ -n $psel ]] || fail "Prometheus $pns/$prom has no serviceMonitorSelector, so it selects no ServiceMonitor"
psel=$(label_selector <<< "$psel")
selected=$("${kube[@]}" -n "$ns" get servicemonitors.monitoring.coreos.com ${psel:+-l "$psel"} -o name 2>&1) ||
  fail "cannot list ServiceMonitors in $ns: ${selected:0:200}"
grep -qx "servicemonitor.monitoring.coreos.com/$sm" <<< "$selected" ||
  fail "Prometheus $pns/$prom does not select ServiceMonitor $ns/$sm: its serviceMonitorSelector '${psel:-<empty>}' does not match the object labels"
nssel=$(jq -c '.spec.serviceMonitorNamespaceSelector // empty' <<< "$promj")
if [[ -z $nssel ]]; then
  [[ $ns == "$pns" ]] ||
    fail "Prometheus $pns/$prom has no serviceMonitorNamespaceSelector, so it reads ServiceMonitors only in $pns, not in $ns"
else
  nssel=$(label_selector <<< "$nssel")
  nsout=$("${kube[@]}" get namespaces ${nssel:+-l "$nssel"} -o name 2>&1) ||
    fail "cannot list namespaces: ${nsout:0:200}"
  grep -qx "namespace/$ns" <<< "$nsout" ||
    fail "Prometheus $pns/$prom does not select namespace $ns: its serviceMonitorNamespaceSelector '$nssel' does not match the namespace labels"
fi

# A target counts only when it matches the CURRENT spec (see the header). `.current` marks
# it; `.idx` is the endpoint index of its pool.
read -r -d '' current_targets <<'JQ' || true
  ($sm.spec.endpoints // []) as $eps
  | ($m | map("\(.metadata.namespace // $ns)/\(.metadata.name)")) as $svcs
  | [.[] | (.scrapePool | ltrimstr($p) | try tonumber catch -1) as $i
      | .discoveredLabels as $d | $eps[$i] as $e
      | .idx = $i
      | .current = ($i >= 0 and $e != null
          and ("\($d.__meta_kubernetes_namespace)/\($d.__meta_kubernetes_service_name)" | IN($svcs[]))
          and (if $e.port then $d.__meta_kubernetes_endpoint_port_name == $e.port
               elif ($e.targetPort | type) == "number" then $d.__meta_kubernetes_pod_container_port_number == ($e.targetPort | tostring)
               else $d.__meta_kubernetes_pod_container_port_name == $e.targetPort end)
          and $d.__metrics_path__ == ($e.path // "/metrics")
          and $d.__scheme__ == ($e.scheme // "http"))]
JQ

# Gate 2: the scrape jobs of this ServiceMonitor, prefix $pool, from a config as JSON. Shard 0 of 1.
read -r -d '' pool_jobs <<'JQ' || true
[.scrape_configs[] | select(.job_name | startswith($p)) | {(.job_name): .}] | add // {}
JQ
# $g (operator jobs) must be contained in $r (running jobs); defaults Prometheus adds are ignored.
# Scalars are compared as text: the Secret has `replacement: 0` where Prometheus prints "0".
read -r -d '' contained <<'JQ' || true
def sub($a; $b):
  if ($a | type) == "object" then ($b | type) == "object" and all($a | keys[]; . as $k | sub($a[$k]; $b[$k]))
  elif ($a | type) == "array" then ($b | type) == "array" and ($a | length) == ($b | length)
    and all(range(0; $a | length); sub($a[.]; $b[.]))
  else ($a | tostring) == ($b | tostring) or ($a == false and $b == null) end;
($g | length) > 0 and ($g | length) == ($r | length) and sub($g; $r)
JQ

# Prometheus discovers the target after its operator config reload, a service-discovery
# refresh and a scrape.
pool="serviceMonitor/$ns/$sm/"
deadline=$((SECONDS + timeout_s))
while :; do
  if reply=$("${kube[@]}" get --raw "/api/v1/namespaces/$pns/services/$psvc:$pport/proxy/api/v1/targets?state=active" 2>&1); then
    targets=$reply
  else
    targets=
  fi
  # Gate 1: a config load after the last spec change. Any failure to read or parse is "not yet".
  fresh=false
  config_time='unknown'
  if rt=$("${kube[@]}" get --raw "/api/v1/namespaces/$pns/services/$psvc:$pport/proxy/api/v1/status/runtimeinfo" 2>&1); then
    config_time=$(jq -r '"\(.data.lastConfigTime) (reloadConfigSuccess=\(.data.reloadConfigSuccess))"' <<< "$rt" 2>/dev/null) || config_time='unreadable'
    fresh=$(jq -r --argjson t "$spec_time" "$epoch_def"'
      (.data.reloadConfigSuccess == true) and ((.data.lastConfigTime | epoch) > $t)' <<< "$rt" 2>/dev/null) || fresh=false
  fi
  # Gate 2: the running config equals the Secret the operator wrote after the last spec change.
  synced=false
  if sec=$("${kube[@]}" -n "$pns" get secret "prometheus-$prom" --show-managed-fields -o json 2>/dev/null) &&
     cfg=$("${kube[@]}" get --raw "/api/v1/namespaces/$pns/services/$psvc:$pport/proxy/api/v1/status/config" 2>/dev/null); then
    sec_time=$(jq -r "$epoch_def"'[.metadata.managedFields // [] | .[] | .time // empty | epoch] | max // 0' <<< "$sec" 2>/dev/null) || sec_time=0
    gen=$(jq -r '.data["prometheus.yaml.gz"] // empty' <<< "$sec" | base64 -d | gunzip | sed 's/[$](SHARD)/0/g' | yq -o=json . | jq -c --arg p "$pool" "$pool_jobs") || gen=
    run=$(jq -r '.data.yaml // empty' <<< "$cfg" | yq -o=json . | jq -c --arg p "$pool" "$pool_jobs") || run=
    if (( sec_time >= spec_time )); then
      synced=$(jq -n --argjson g "${gen:-null}" --argjson r "${run:-null}" "$contained" 2>/dev/null) || synced=false
    fi
  fi
  if [[ -n $targets ]]; then
    mine=$(jq -c --arg p "$pool" --arg ns "$ns" --argjson sm "$smj" --argjson m "$matched" \
      "[.data.activeTargets[] | select(.scrapePool | startswith(\$p))] | $current_targets" <<< "$targets") || mine='[]'
    up=$(jq '[.[] | select(.health == "up")] | length' <<< "$mine")
    total=$(jq 'length' <<< "$mine")
    stale=$(jq '[.[] | select(.current | not)] | length' <<< "$mine")
    covered=$(jq '[.[] | select(.current) | .idx] | unique | length' <<< "$mine")
    [[ $fresh == true && $synced == true ]] && (( stale == 0 && covered == nep && up >= min_targets && up == total )) && break
  fi
  if (( SECONDS >= deadline )); then
    [[ -n $targets ]] || fail "Prometheus API on $pns/$psvc:$pport is unreachable: ${reply:0:300}"
    [[ $fresh == true ]] ||
      fail "Prometheus $pns/$psvc has not loaded a config since the spec of ServiceMonitor $ns/$sm last changed (epoch $spec_time) after ${timeout_s}s: last config load $config_time; the operator reload is pending or the edit changed no generated config"
    [[ $synced == true ]] ||
      fail "Prometheus $pns/$psvc runs a config whose scrape jobs for ServiceMonitor $ns/$sm differ from the Secret prometheus-$prom the operator wrote (or the Secret is older than the last spec change, epoch $spec_time) after ${timeout_s}s: the operator or Prometheus reload is pending, or Prometheus loaded an old config"
    if (( total == 0 )); then
      fail "Prometheus lists no active target for ServiceMonitor $ns/$sm after ${timeout_s}s: no running pod has the endpoint port or targetPort, or Prometheus has not reloaded yet (Prometheus resource selects the object; selector matched $nmatch Service)"
    fi
    if (( stale > 0 )); then
      fail "Prometheus still lists $stale of $total targets of ServiceMonitor $ns/$sm that do not match its current spec after ${timeout_s}s (config reload pending, or no running pod has the endpoint port): $(jq -r '[.[] | select(.current | not) | "\(.scrapePool) \(.scrapeUrl)"] | join("; ")' <<< "$mine")"
    fi
    if (( covered < nep )); then
      fail "ServiceMonitor $ns/$sm has $nep endpoints but Prometheus lists targets for $covered of them"
    fi
    fail "ServiceMonitor $ns/$sm has $up of $total targets up (need $min_targets and none down): $(jq -r '[.[] | select(.health != "up") | "\(.scrapeUrl) \(.health) \(.lastError)"] | join("; ")' <<< "$mine")"
  fi
  sleep 5
done

jq -nc --arg sm "$ns/$sm" --arg sel "$selector" --argjson m "$nmatch" --argjson up "$up" \
  '{servicemonitor:$sm,selector:$sel,matched_services:$m,targets_up:$up}' | sed 's/^/ASSERTION_DETAIL: /'
echo "ASSERTION_RESULT: PASS"
