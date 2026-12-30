#!/usr/bin/env bash
# DEPTH: L3
# Example: {type: metrics-scrapeable, namespace: test, service: web, port: metrics,
#           path: /metrics, metrics: [nginx_up, nginx_http_requests_total]}
# Scrapes the Service through the API server proxy, as Prometheus would, and checks
# the reply: HTTP 200, a Prometheus or OpenMetrics text Content-Type, every line a
# comment or a valid sample, and every name in `metrics` present as a sample.
# `port` is a number or a Service port name. `timeout` (default 60) is the ceiling
# in seconds for the Service to start answering.
# Limit: the check proves the text format and the metric names, not their values.
set -euo pipefail

# shellcheck source=./lib/kube-proxy.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/kube-proxy.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp=$(mktemp -d)
helpers=()
cleanup() {
  local rc=$? pid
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
svc=$(jq -er '.service' <<< "$config") || fail "service is required"
port=$(jq -er '.port' <<< "$config") || fail "port is required"
path=$(jq -er '.path // "/metrics"' <<< "$config")
timeout_s=$(jq -er '.timeout // 60' <<< "$config")
want=()
while IFS= read -r m; do want+=("$m"); done < <(jq -r '.metrics // [] | .[]' <<< "$config")
[[ $ns =~ ^[a-z0-9][a-z0-9-]*$ && $ns == "${NAMESPACE:-$(yq '.product.namespace' "$1")}" &&
   $svc =~ ^[a-z0-9][a-z0-9.-]*$ && $port =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "invalid namespace, service or port"
[[ $path == /* && $timeout_s =~ ^[1-9][0-9]*$ ]] || fail "invalid path or timeout"
(( ${#want[@]} > 0 )) || fail "metrics must list at least one metric name"
for m in "${want[@]}"; do
  [[ $m =~ ^[a-zA-Z_:][a-zA-Z0-9_:]*$ ]] || fail "invalid metric name '$m'"
done

start_kube_proxy "$tmp/proxy"
url=$(proxy_url "$ns" "$svc:$port" "$path")

# The Service can lag behind pod readiness: retry until the ceiling.
code=000
deadline=$((SECONDS + timeout_s))
while :; do
  code=$(curl -q -gsS --noproxy '*' --max-time 10 -D "$tmp/headers" -o "$tmp/body" -w '%{http_code}' "$url" 2>"$tmp/curl.err") || code=000
  [[ $code == 200 ]] && break
  (( SECONDS < deadline )) || fail "GET $path on service $ns/$svc:$port returned HTTP $code after ${timeout_s}s $(head -c 200 "$tmp/curl.err")"
  sleep 3
done

ctype=$(tr -d '\r' < "$tmp/headers" | awk 'tolower($1)=="content-type:"{ $1=""; print tolower($0) }' | tail -n 1)
[[ $ctype == *text/plain* || $ctype == *application/openmetrics-text* ]] ||
  fail "$path on $svc answered Content-Type '${ctype# }', not Prometheus text (text/plain or application/openmetrics-text)"

# A sample line is: name[{labels}] value [timestamp]. Comments and blank lines pass.
value='[-+]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][-+]?[0-9]+)?|[-+]?Inf|NaN'
bad=$(grep -Evn "^[[:space:]]*(#.*)?$|^[a-zA-Z_:][a-zA-Z0-9_:]*(\{.*\})?[[:space:]]+($value)([[:space:]]+-?[0-9]+)?[[:space:]]*$" "$tmp/body" | head -n 1 || true)
[[ -z $bad ]] || fail "$path on $svc is not Prometheus text format; first bad line: ${bad:0:200}"
grep -Ev '^[[:space:]]*(#|$)' "$tmp/body" | sed -E 's/^([a-zA-Z_:][a-zA-Z0-9_:]*).*/\1/' | sort -u > "$tmp/names" || true
samples=$(grep -Evc '^[[:space:]]*(#|$)' "$tmp/body" || true)
(( samples > 0 )) || fail "$path on $svc returned no samples"

missing=()
for m in "${want[@]}"; do
  grep -Fxq -- "$m" "$tmp/names" || missing+=("$m")
done
(( ${#missing[@]} == 0 )) || fail "metrics missing from $path on $svc: ${missing[*]} (found $(wc -l < "$tmp/names" | tr -d ' ') metric names)"

jq -nc --arg s "$ns/$svc:$port" --arg p "$path" --argjson n "$samples" --argjson w "$(jq -c '.metrics' <<< "$config")" \
  '{service:$s,path:$p,samples:$n,metrics_present:$w}' | sed 's/^/ASSERTION_DETAIL: /'
echo "ASSERTION_RESULT: PASS"
