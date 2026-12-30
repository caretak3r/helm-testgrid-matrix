#!/usr/bin/env bash
# DEPTH: L3
# Example: {type: otlp-export, namespace: test, service: otel-collector,
#           otlp_port: 4318, metrics_port: 8888, log_deployment: otel-collector}
# Sends three spans and three metric points as OTLP/HTTP JSON to the collector
# Service through the API server proxy and proves the collector took them in. The
# collector self-telemetry (`metrics_port`, path /metrics) must show the accepted
# and the exporter-sent counters rise by at least three per signal, and the refused
# counters must not rise. Every POST must answer HTTP 200 with no rejected items.
# Optional `log_deployment`: the collector debug exporter must also print the
# unique service.name of this run, which proves the content, not only the counts.
# Optional `signals` (default [traces, metrics]) and `timeout` (default 60 seconds).
# Limit: needs an OTLP/HTTP receiver and a pipeline per chosen signal. Without
# `log_deployment`, other senders to the same collector can raise the counters.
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
oport=$(jq -er '.otlp_port // 4318' <<< "$config")
mport=$(jq -er '.metrics_port // 8888' <<< "$config")
logdep=$(jq -er '.log_deployment // ""' <<< "$config")
timeout_s=$(jq -er '.timeout // 60' <<< "$config")
signals=()
while IFS= read -r s; do signals+=("$s"); done < <(jq -r '.signals // ["traces", "metrics"] | .[]' <<< "$config")
[[ $ns =~ ^[a-z0-9][a-z0-9-]*$ && $ns == "${NAMESPACE:-$(yq '.product.namespace' "$1")}" &&
   $svc =~ ^[a-z0-9][a-z0-9.-]*$ && $oport =~ ^[a-z0-9][a-z0-9-]*$ && $mport =~ ^[a-z0-9][a-z0-9-]*$ &&
   $logdep =~ ^[a-z0-9.-]*$ ]] || fail "invalid namespace, service, port or deployment"
[[ $timeout_s =~ ^[1-9][0-9]*$ ]] || fail "timeout must be a positive integer"
(( ${#signals[@]} > 0 )) || fail "signals must not be empty"
for s in "${signals[@]}"; do
  [[ $s == traces || $s == metrics ]] || fail "signals accepts traces and metrics, not '$s'"
done

n=3
run_id=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
marker="cts-otlp-probe-$run_id"
now_ns="$(date +%s)000000000"
resource='{"attributes":[{"key":"service.name","value":{"stringValue":"'"$marker"'"}}]}'

# Sum one collector counter over all label sets; accepts the optional _total suffix.
counter() {
  awk -v n="$1" '$0 !~ /^#/ { split($1, a, "{"); if (a[1] == n || a[1] == n "_total") s += $2 } END { printf "%.0f\n", s }' "$2"
}
self_metrics() {
  curl -q -gsS --noproxy '*' --max-time 10 -o "$1" "$(proxy_url "$ns" "$svc:$mport" /metrics)" ||
    fail "collector self-telemetry on $ns/$svc:$mport /metrics is unreachable"
}
# One line per counter: signal accepted refused sent.
metric_names() {
  case $1 in
    traces) echo "otelcol_receiver_accepted_spans otelcol_receiver_refused_spans otelcol_exporter_sent_spans" ;;
    metrics) echo "otelcol_receiver_accepted_metric_points otelcol_receiver_refused_metric_points otelcol_exporter_sent_metric_points" ;;
  esac
}
read_counters() { # <signal> <file>: accepted refused sent
  local a r s
  read -r a r s <<< "$(metric_names "$1")"
  echo "$(counter "$a" "$2") $(counter "$r" "$2") $(counter "$s" "$2")"
}

payload() {
  local i ids=""
  case $1 in
    traces)
      for i in $(seq 1 "$n"); do
        ids="$ids${ids:+,}"'{"traceId":"'"$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"'","spanId":"'"$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"'","name":"cts-probe-'"$i"'","kind":1,"startTimeUnixNano":"'"$now_ns"'","endTimeUnixNano":"'"$now_ns"'"}'
      done
      echo '{"resourceSpans":[{"resource":'"$resource"',"scopeSpans":[{"scope":{"name":"cts"},"spans":['"$ids"']}]}]}' ;;
    metrics)
      for i in $(seq 1 "$n"); do
        ids="$ids${ids:+,}"'{"asDouble":'"$i"',"timeUnixNano":"'"$now_ns"'"}'
      done
      echo '{"resourceMetrics":[{"resource":'"$resource"',"scopeMetrics":[{"scope":{"name":"cts"},"metrics":[{"name":"cts_probe_'"$run_id"'","gauge":{"dataPoints":['"$ids"']}}]}]}]}' ;;
  esac
}

start_kube_proxy "$tmp/proxy"
self_metrics "$tmp/before"

for s in "${signals[@]}"; do
  payload "$s" > "$tmp/$s.json"
  code=$(curl -q -gsS --noproxy '*' --max-time 15 -o "$tmp/$s.reply" -w '%{http_code}' -H 'Content-Type: application/json' \
    --data-binary "@$tmp/$s.json" "$(proxy_url "$ns" "$svc:$oport" "/v1/$s")" 2>"$tmp/curl.err") || code=000
  [[ $code == 200 ]] ||
    fail "OTLP/HTTP POST /v1/$s to $ns/$svc:$oport returned HTTP $code: $({ head -c 200 "$tmp/$s.reply"; head -c 200 "$tmp/curl.err"; } 2>/dev/null | tr '\n' ' ')"
  jq -e '(.partialSuccess.rejectedSpans // 0) == 0 and (.partialSuccess.rejectedDataPoints // 0) == 0' "$tmp/$s.reply" >/dev/null 2>&1 ||
    fail "collector rejected part of the $s payload: $(head -c 200 "$tmp/$s.reply")"
done

# Batch processors and exporters flush after a delay: poll until the ceiling.
deadline=$((SECONDS + timeout_s))
while :; do
  self_metrics "$tmp/after"
  pending=()
  for s in "${signals[@]}"; do
    read -r a0 r0 s0 <<< "$(read_counters "$s" "$tmp/before")"
    read -r a1 r1 s1 <<< "$(read_counters "$s" "$tmp/after")"
    (( r1 == r0 )) || fail "collector refused $((r1 - r0)) $s items"
    (( a1 - a0 >= n )) || pending+=("$s accepted +$((a1 - a0))/$n")
    (( s1 - s0 >= n )) || pending+=("$s exported +$((s1 - s0))/$n")
  done
  if [[ -n $logdep ]]; then
    kubectl --context "$KUBE_CONTEXT" -n "$ns" logs "deploy/$logdep" --since=10m > "$tmp/logs" 2>/dev/null || true
    grep -Fq -- "$marker" "$tmp/logs" || pending+=("service.name $marker not in logs of $logdep")
  fi
  (( ${#pending[@]} == 0 )) && break
  (( SECONDS < deadline )) || fail "collector $ns/$svc did not take in the OTLP data within ${timeout_s}s: ${pending[*]}"
  sleep 2
done

jq -nc --arg m "$marker" --argjson n "$n" --arg sig "${signals[*]}" \
  '{marker:$m,items_per_signal:$n,signals:($sig|split(" "))}' | sed 's/^/ASSERTION_DETAIL: /'
echo "ASSERTION_RESULT: PASS"
