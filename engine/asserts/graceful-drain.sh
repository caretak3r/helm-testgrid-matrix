#!/usr/bin/env bash
# DEPTH: L3
# Use only on an isolated test cluster. This assertion rolling-restarts ONE Deployment.
# Example: {type: graceful-drain, namespace: test, deployment: web, service: web,
#           port: 8080, path: /stream, min_terminating_seconds: 8}
# Load runs through the Service (API server proxy) during the restart. The path
# must keep each request open for several seconds, so a Pod that stops serving
# at SIGTERM cuts requests. Every old Pod must stay Terminating for at least
# min_terminating_seconds (its preStop drain) and must not outlive its
# terminationGracePeriodSeconds. Needs two or more Ready replicas.
# Limit: a Pod that ignores SIGTERM and keeps serving until SIGKILL also passes,
# because the Service sees no gap. The check proves the drain window and zero
# failed requests, not that the preStop hook alone caused them.
set -euo pipefail

# shellcheck source=./lib/assert-helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/assert-helpers.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp=$(mktemp -d)
helpers=()
cleanup() {
  local rc=$? pid
  touch "$tmp/stop"
  for pid in ${helpers[@]+"${helpers[@]}"}; do kill "$pid" 2>/dev/null || true; done
  wait || true
  rm -rf "$tmp"
  if (( rc != 0 )); then echo "ASSERTION_RESULT: FAIL"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

[[ -n ${KUBE_CONTEXT:-} ]] || fail "set KUBE_CONTEXT to the test cluster"
[[ $2 =~ ^[0-9]+$ ]] || fail "invalid assertion index"
config=$(yq -o=json ".asserts[$2]" "$1")
ns=$(jq -er '.namespace' <<< "$config") || fail "namespace is required"
deploy=$(jq -er '.deployment' <<< "$config") || fail "deployment is required"
svc=$(jq -er '.service' <<< "$config") || fail "service is required"
port=$(jq -er '.port' <<< "$config") || fail "port is required"
path=$(jq -er '.path' <<< "$config") || fail "path is required"
min_term=$(jq -er '.min_terminating_seconds' <<< "$config") || fail "min_terminating_seconds is required"
workers=$(jq -er '.workers // 4' <<< "$config")
[[ $ns =~ ^[a-z0-9][a-z0-9-]*$ && $ns == "${NAMESPACE:-$(yq '.product.namespace' "$1")}" &&
   $deploy =~ ^[a-z0-9][a-z0-9.-]*$ && $svc =~ ^[a-z0-9][a-z0-9.-]*$ ]] || fail "invalid namespace, deployment or service"
[[ $path == /* && $port =~ ^[1-9][0-9]{0,4}$ && $port -le 65535 ]] || fail "invalid HTTP path or port"
[[ $min_term =~ ^[1-9][0-9]*$ && $workers =~ ^[1-9][0-9]*$ && $workers -le 16 ]] ||
  fail "min_terminating_seconds must be positive and workers 1-16"
kube=(kubectl --context "$KUBE_CONTEXT" -n "$ns")
api() { "${kube[@]}" --request-timeout=10s "$@"; }

dep=$(api get deployment "$deploy" -o json) || fail "cannot read deployment $deploy"
selector=$(jq -er '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")' <<< "$dep") ||
  fail "deployment $deploy needs spec.selector.matchLabels"
grace=$(jq -er '.spec.template.spec.terminationGracePeriodSeconds // 30' <<< "$dep")
jq -e '.spec.replicas >= 2 and .status.readyReplicas == .spec.replicas and .status.updatedReplicas == .spec.replicas' \
  <<< "$dep" >/dev/null || fail "deployment $deploy needs two or more Ready replicas and a finished rollout"
(( grace >= min_term )) ||
  fail "terminationGracePeriodSeconds $grace is below min_terminating_seconds $min_term"

# Pin every request to the Service, never to one Pod.
kubectl --context "$KUBE_CONTEXT" proxy --port=0 > "$tmp/proxy" 2>&1 &
proxy=$!
helpers+=("$proxy")
for _ in {1..100}; do
  kill -0 "$proxy" 2>/dev/null || fail "kubectl proxy exited"
  pport=$(sed -nE 's/^Starting to serve on 127\.0\.0\.1:([0-9]+).*/\1/p' "$tmp/proxy")
  [[ -n $pport ]] && break
  sleep 0.1
done
[[ ${pport:-} =~ ^[0-9]+$ ]] || fail "kubectl proxy did not start"
url="http://127.0.0.1:$pport/api/v1/namespaces/$ns/services/$svc:$port/proxy$path"

probe() {
  curl -q -gsS --noproxy '*' --max-time "$((grace + 5))" -o /dev/null -w '%{http_code}' "$url"
}
[[ $(probe) =~ ^2[0-9][0-9]$ ]] || fail "baseline request through service $svc failed before the restart"

# Each line: start end http_code curl_exit. A cut body ends with curl exit 18.
worker() {
  local s e code rc
  while [[ ! -e $tmp/stop ]]; do
    s=$(date +%s); rc=0
    code=$(probe) || rc=$?
    e=$(date +%s)
    echo "$s $e ${code:-000} $rc" >> "$tmp/res.$1"
  done
}
# Each line: epoch uid T|R. T means the Pod carries a deletionTimestamp.
monitor() {
  while :; do
    api get pods -l "$selector" -o json 2>/dev/null |
      jq -r --arg now "$(date +%s)" \
        '.items[] | "\($now) \(.metadata.uid) \(if .metadata.deletionTimestamp then "T" else "R" end)"' \
      >> "$tmp/mon" || true
    sleep 0.3
  done
}

wpids=()
for w in $(seq 1 "$workers"); do
  worker "$w" &
  wpids+=("$!")
done
monitor &
helpers+=("$!")
sleep 3
api rollout restart "deployment/$deploy" >/dev/null || fail "rollout restart failed"
"${kube[@]}" rollout status "deployment/$deploy" --timeout="$((grace * 3 + 60))s" >/dev/null ||
  fail "rollout of $deploy did not finish"
deadline=$((SECONDS + grace + 15))
while :; do
  terminating=$(api get pods -l "$selector" -o json |
    jq '[.items[] | select(.metadata.deletionTimestamp != null)] | length') || fail "cannot list pods of $deploy"
  (( terminating == 0 )) && break
  (( SECONDS < deadline )) || fail "an old pod is still Terminating after the grace period"
  sleep 0.5
done
touch "$tmp/stop"
wait "${wpids[@]}"

cat "$tmp"/res.* > "$tmp/all" 2>/dev/null || fail "no requests ran"
total=$(wc -l < "$tmp/all" | tr -d ' ')
bad=$(awk '$3 !~ /^2[0-9][0-9]$/ || $4 != 0' "$tmp/all")
if [[ -n $bad ]]; then
  # sed reads all of $bad, so no writer gets SIGPIPE (exit 141) under pipefail.
  sed -n '1,5s/^/FAILED REQUEST (start end code curl_exit): /p' <<< "$bad" >&2
  fail "$(wc -l <<< "$bad" | tr -d ' ') of $total requests failed during the rolling restart"
fi
(( total >= workers * 2 )) || fail "only $total requests ran; no real load"

# One line per terminating Pod: first and last epoch seen Terminating.
awk '$3=="T"{ if(!($2 in a)) a[$2]=$1; b[$2]=$1 } END{ for(u in a) print u, a[u], b[u] }' "$tmp/mon" > "$tmp/windows"
[[ -s $tmp/windows ]] || fail "no old pod was observed Terminating"
# Polling and whole-second clocks cost up to 2 seconds of the observed window.
slack=2
while read -r uid t0 t1; do
  held=$((t1 - t0))
  (( held + slack >= min_term )) ||
    fail "pod $uid stayed Terminating for about ${held}s, below preStop drain of ${min_term}s"
  (( held <= grace + slack )) || fail "pod $uid stayed Terminating ${held}s, over its ${grace}s grace period"
done < "$tmp/windows"

jq -nc --arg d "$deploy" --argjson total "$total" \
  --argjson pods "$(wc -l < "$tmp/windows" | tr -d ' ')" --argjson min "$min_term" \
  '{deployment:$d,requests:$total,drained_pods:$pods,min_terminating_seconds:$min,non_2xx:0}' |
  sed 's/^/ASSERTION_DETAIL: /'
echo "ASSERTION_RESULT: PASS"
