#!/usr/bin/env bash
# DEPTH: L3
# Use only on an isolated test cluster. This assertion evicts ONE release Pod.
# Example: {type: pdb-disruption, namespace: test, pdb: web, port: 8080, path: /stream}
# Give the minAvailable budget one spare replica. Use a container port with a
# preStop hook and an HTTP endpoint that flushes headers, then streams a finite
# body for several seconds within the termination grace period.
set -euo pipefail

# shellcheck source=./lib/assert-helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert-helpers.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp=$(mktemp -d)
cleanup() {
  local rc=$? pid
  for pid in $(jobs -pr); do kill "$pid" 2>/dev/null || true; done
  wait || true
  rm -f "$tmp"/{forward,headers.*,code.*}
  rmdir "$tmp"
  if (( rc != 0 )); then echo "ASSERTION_RESULT: FAIL"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

[[ -n ${KUBE_CONTEXT:-} ]] || fail "set KUBE_CONTEXT to the test cluster"
[[ $2 =~ ^[0-9]+$ ]] || fail "invalid assertion index"
config=$(yq -o=json ".asserts[$2]" "$1")
RELEASE=${RELEASE:-$(yq -e '.product.release' "$1")}
ns=$(jq -er '.namespace' <<< "$config") || fail "namespace is required"
pdb=$(jq -er '.pdb' <<< "$config") || fail "pdb is required"
port=$(jq -er '.port' <<< "$config") || fail "port is required"
path=$(jq -er '.path' <<< "$config") || fail "path is required"
[[ $ns =~ ^[a-z0-9][a-z0-9-]*$ && $ns == "${NAMESPACE:-$(yq '.product.namespace' "$1")}" &&
   $pdb =~ ^[a-z0-9][a-z0-9.-]*$ && $RELEASE =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "invalid release, namespace or budget"
[[ $path == /* && $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] || fail "invalid HTTP path or port"
kube=(kubectl --context "$KUBE_CONTEXT" -n "$ns")
api() { "${kube[@]}" --request-timeout=10s "$@"; }

# Use the controller's resolved desiredHealthy so percentage budgets work too.
budget=$(api get pdb "$pdb" -o json) || fail "cannot read budget $pdb"
jq -e '.spec.minAvailable != null and .spec.selector != null and .metadata.uid != null
  and .metadata.generation != null and .metadata.generation == .status.observedGeneration
  and .status.desiredHealthy > 0 and .status.disruptionsAllowed == 1
  and .status.currentHealthy == .status.desiredHealthy + 1' <<< "$budget" >/dev/null ||
  fail "budget $pdb must have a current minAvailable status and exactly one spare replica"

# The named budget and the release must both select the two Ready Pods.
pods=$(api get pods -l "$(selector_for_release)" -o json) || fail "cannot read release pods"
pair=$(jq -er --arg ns "$ns" --arg release "$RELEASE" --argjson port "$port" --argjson budget "$budget" '
  def matches($s):
    .metadata.labels as $l |
    all($s.matchLabels // {} | to_entries[]; $l[.key] == .value) and
    all($s.matchExpressions[]?;
      .key as $k |
      if .operator == "In" then (.values | index($l[$k])) != null
      elif .operator == "NotIn" then (.values | index($l[$k])) == null
      elif .operator == "Exists" then $l | has($k)
      elif .operator == "DoesNotExist" then $l | has($k) | not
      else false end);
  [.items[] | select(.metadata.namespace == $ns and .metadata.uid and
    .metadata.labels["app.kubernetes.io/instance"] == $release and matches($budget.spec.selector)
    and .metadata.deletionTimestamp == null and .status.phase == "Running"
    and any(.metadata.ownerReferences[]?; .controller == true)
    and any(.status.conditions[]?; .type == "Ready" and .status == "True"))]
  | if length < 2 then error("need two Ready release pods") else . end
  | . as $ready
  | first(.[] | select(.spec.terminationGracePeriodSeconds > 0 and
      any(.spec.containers[]; (.lifecycle.preStop | length) > 0 and
        any(.ports[]?; .containerPort == $port and (.protocol // "TCP") == "TCP")))) as $target
  | first($ready[] | select(.metadata.uid != $target.metadata.uid)) as $other
  | [$target.metadata.name, $target.metadata.uid, $target.spec.terminationGracePeriodSeconds,
     $other.metadata.name, $other.metadata.uid] | @tsv' <<< "$pods") ||
  fail "need two matching Ready pods and a serving container with preStop and positive grace"
read -r victim uid grace other other_uid <<< "$pair"

# Pin both requests to the victim. A Service could send them to a survivor.
"${kube[@]}" port-forward --address 127.0.0.1 "pod/$victim" ":$port" > "$tmp/forward" 2>&1 &
forward=$!
for _ in {1..100}; do
  kill -0 "$forward" 2>/dev/null || fail "port-forward exited"
  local_port=$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) -> .*/\1/p' "$tmp/forward")
  [[ -n $local_port ]] && break
  sleep 0.1
done
[[ $local_port =~ ^[0-9]+$ ]] || fail "port-forward did not start"

for i in 1 2; do
  curl -q -gsS --noproxy '*' --max-time "$grace" --dump-header "$tmp/headers.$i" \
    -o /dev/null -w '%{http_code}' "http://127.0.0.1:$local_port$path" > "$tmp/code.$i" &
  probes[i]=$!
done

in_flight() {
  [[ ! -s $tmp/code.$1 ]] && kill -0 "${probes[$1]}" 2>/dev/null
}

# Require a framed response so a connection reset or early EOF cannot pass.
for i in 1 2; do
  framed=false
  for _ in {1..100}; do
    if ! in_flight "$i"; then
      fail "no in-flight request (HTTP $(cat "$tmp/code.$i"))"
    fi
    if grep -Eq '^HTTP/[^ ]+ 2[0-9][0-9]' "$tmp/headers.$i" 2>/dev/null &&
       grep -Eiq '^(content-length: *[1-9]|transfer-encoding: *chunked)' "$tmp/headers.$i"; then
      framed=true
      break
    fi
    sleep 0.1
  done
  [[ $framed == true ]] || fail "no framed in-flight response"
done

evict() {
  jq -nc --arg ns "$ns" --arg pod "$1" --arg uid "$2" '
    {apiVersion:"policy/v1",kind:"Eviction",metadata:{namespace:$ns,name:$pod},
     deleteOptions:{preconditions:{uid:$uid}}}' |
    api create --raw "/api/v1/namespaces/$ns/pods/$1/eviction${3:-}" -f -
}

for i in 1 2; do
  in_flight "$i" || fail "request $i is no longer in-flight before eviction"
done
evict "$victim" "$uid" | jq -e '.status=="Success"' >/dev/null || fail "first eviction failed"
api get pod "$victim" -o json |
  jq -e --arg uid "$uid" '.metadata.uid == $uid and .metadata.deletionTimestamp != null' >/dev/null ||
  fail "$victim is not terminating"
for i in 1 2; do
  in_flight "$i" || fail "request $i was not in-flight during termination"
done

# A stale budget can also return TooManyRequests. Confirm exhaustion and
# ask the API server to enforce it without risking a second disruption.
api get pdb "$pdb" -o json |
  jq -e --argjson old "$budget" '.metadata.uid == $old.metadata.uid and
    .metadata.generation == $old.metadata.generation and .status.observedGeneration == .metadata.generation
    and .status.disruptionsAllowed == 0' >/dev/null || fail "budget $pdb was not exhausted"
if denial=$(evict "$other" "$other_uid" '?dryRun=All' 2>&1); then
  fail "second eviction was admitted"
fi
[[ $denial == *"(TooManyRequests): Cannot evict pod as it would violate the pod's disruption budget."* ]] ||
  fail "expected disruption budget denial, got $denial"

for i in 1 2; do
  wait "${probes[$i]}" || fail "request $i did not drain cleanly"
  codes[i]=$(cat "$tmp/code.$i")
  [[ ${codes[$i]} =~ ^2[0-9][0-9]$ ]] || fail "request $i returned HTTP ${codes[$i]}"
done
"${kube[@]}" wait --for=delete "pod/$victim" --timeout="${grace}s" >/dev/null ||
  fail "timed out waiting for deletion of $victim"
api get events --field-selector "involvedObject.uid=$uid,reason=FailedPreStopHook" -o json |
  jq -e '.items == []' >/dev/null || fail "FailedPreStopHook event found or events unavailable"

jq -nc --arg pdb "$pdb" --arg evicted "$victim" --arg blocked "$other" --argjson grace "$grace" \
  --argjson codes "[${codes[1]},${codes[2]}]" \
  '{pdb:$pdb,evicted:$evicted,blocked:$blocked,grace_seconds:$grace,http_codes:$codes,http_5xx:0}' |
  sed 's/^/ASSERTION_DETAIL: /'
echo "ASSERTION_RESULT: PASS"
