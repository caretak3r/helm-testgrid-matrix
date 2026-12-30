#!/usr/bin/env bats
# The curl stub plays the collector: it keeps accepted, refused and sent counters
# per signal (they start at 100 and 0) and serves them as self-telemetry. CASE
# picks the failure to inject. The kubectl stub serves `kubectl proxy` and the log.
setup() {
  ASSERTS="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export D="$BATS_TEST_TMPDIR" KUBE_CONTEXT=kind-isolated NAMESPACE=test
  export PATH="$D:$PATH"
  write_scenario ""
  for s in traces metrics; do echo 100 > "$D/acc_$s"; echo 0 > "$D/ref_$s"; echo 100 > "$D/sent_$s"; done

  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ "$1 $2" == "--context kind-isolated" ]] || exit 10
shift 2
if [[ $1 == proxy ]]; then
  [[ ${CASE:-} != no_proxy ]] || exit 1
  echo "$$" >> "$D/pids"
  echo 'Starting to serve on 127.0.0.1:32101'
  exec /bin/sleep 60
fi
[[ "$*" == '-n test logs deploy/otel --since=10m' ]] || exit 11
[[ ${CASE:-} != no_log ]] || { echo 'nothing here'; exit 0; }
marker=$(grep -oh 'cts-otlp-probe-[0-9a-f]*' "$D"/posted.* | head -n 1)
echo "service.name: Str($marker)"
STUB
  cat > "$D/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$$" >> "$D/pids"
out= data=
while (($#)); do
  case $1 in -o) out=$2; shift ;; --data-binary) data=${2#@}; shift ;; esac
  url=$1; shift
done
base='http://127.0.0.1:32101/api/v1/namespaces/test/services/otel'
bump() { echo $(( $(cat "$D/$1_$2") + 3 )) > "$D/$1_$2"; }
apply() { # <signal>
  case ${CASE:-} in
    refused) bump ref "$1" ;;
    no_accept) ;;
    no_export) bump acc "$1" ;;
    *) bump acc "$1"; bump sent "$1" ;;
  esac
}
case $url in
  "$base:8888/proxy/metrics")
    [[ ${CASE:-} != self_down ]] || exit 7
    echo 1 >> "$D/gets"
    if [[ ${CASE:-} == late && -e "$D/deferred" && $(wc -l < "$D/gets") -ge 3 ]]; then
      for s in $(cat "$D/deferred"); do CASE=ok apply "$s"; done
      rm "$D/deferred"
    fi
    suffix=_total; [[ ${CASE:-} != nosuffix ]] || suffix=
    {
      echo "# TYPE otelcol_receiver_accepted_spans$suffix counter"
      echo "otelcol_receiver_accepted_spans$suffix{receiver=\"otlp\",transport=\"http\"} $(cat "$D/acc_traces")"
      echo "otelcol_receiver_refused_spans$suffix{receiver=\"otlp\",transport=\"http\"} $(cat "$D/ref_traces")"
      echo "otelcol_exporter_sent_spans$suffix{exporter=\"debug\"} $(cat "$D/sent_traces")"
      echo "otelcol_receiver_accepted_metric_points$suffix{receiver=\"otlp\"} $(cat "$D/acc_metrics")"
      echo "otelcol_receiver_refused_metric_points$suffix{receiver=\"otlp\"} $(cat "$D/ref_metrics")"
      echo "otelcol_exporter_sent_metric_points$suffix{exporter=\"debug\"} $(cat "$D/sent_metrics")"
    } > "$out"
    echo 200 ;;
  "$base:4318/proxy/v1/traces" | "$base:4318/proxy/v1/metrics")
    sig=${url##*/}
    cp "$data" "$D/posted.$sig"
    echo "$sig" >> "$D/signals"
    if [[ ${CASE:-} == http404 && $sig == metrics ]]; then echo '404 page not found' > "$out"; echo 404; exit 0; fi
    if [[ ${CASE:-} == partial ]]; then echo '{"partialSuccess":{"rejectedSpans":"2"}}' > "$out"; echo 200; exit 0; fi
    if [[ ${CASE:-} == late ]]; then echo "$sig" >> "$D/deferred"; else apply "$sig"; fi
    echo '{"partialSuccess":{}}' > "$out"
    echo 200 ;;
  *) echo "unexpected url $url" >&2; exit 21 ;;
esac
STUB
  chmod +x "$D/kubectl" "$D/curl"
  printf '#!/bin/bash\nexec /bin/sleep 0.1\n' > "$D/sleep"
  chmod +x "$D/sleep"
}

write_scenario() {
  cat > "$D/scenario.yaml" <<YAML
id: otlp
cluster:
  provider: kind
product:
  chart: chart/
  release: shop
  namespace: test
asserts:
  - type: pods-ready
    namespace: test
  - type: otlp-export
    namespace: test
    service: otel
    log_deployment: otel
    timeout: 2
${1}
YAML
}

teardown() {
  if [[ -s "$D/pids" ]]; then
    while read -r pid; do
      ! kill -0 "$pid" 2>/dev/null || { echo "leaked child $pid"; return 1; }
    done < "$D/pids"
  fi
}

check_failure() {
  CASE="$1" run bash "$ASSERTS/otlp-export.sh" "$D/scenario.yaml" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* && "$output" != *"ASSERTION_RESULT: PASS"* ]]
  [[ "$output" == *"$2"* ]]
}

@test "otlp-export is executable, carries DEPTH L3 and is registered at L3" {
  [ -x "$ASSERTS/otlp-export.sh" ]
  grep -q '^# DEPTH: L3$' "$ASSERTS/otlp-export.sh"
  grep -q '^otlp-export: L3$' "$ASSERTS/registry.yaml"
}

@test "traces and metrics that the collector accepts and exports pass" {
  CASE=ok run bash "$ASSERTS/otlp-export.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *'"items_per_signal":3,"signals":["traces","metrics"]'* ]]
  [[ "${lines[-1]}" == "ASSERTION_RESULT: PASS" ]]
}

@test "the payloads hold three spans and three metric points with valid ids" {
  CASE=ok run bash "$ASSERTS/otlp-export.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  jq -e '.resourceSpans[0].scopeSpans[0].spans | length == 3 and all(.[]; (.traceId | test("^[0-9a-f]{32}$")) and (.spanId | test("^[0-9a-f]{16}$")))' "$D/posted.traces"
  jq -e '.resourceMetrics[0].scopeMetrics[0].metrics[0].gauge.dataPoints | length == 3' "$D/posted.metrics"
  marker=$(jq -r '.resourceSpans[0].resource.attributes[0].value.stringValue' "$D/posted.traces")
  [[ $marker == cts-otlp-probe-* ]]
  [ "$(jq -r '.resourceMetrics[0].resource.attributes[0].value.stringValue' "$D/posted.metrics")" = "$marker" ]
}

@test "counters that rise after a delay still pass" {
  CASE=late run bash "$ASSERTS/otlp-export.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "counters without the _total suffix are read" {
  CASE=nosuffix run bash "$ASSERTS/otlp-export.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "signals traces sends no metrics" {
  write_scenario "    signals: [traces]"
  CASE=ok run bash "$ASSERTS/otlp-export.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [ "$(cat "$D/signals")" = "traces" ]
}

@test "an HTTP error from the receiver fails and names the signal" {
  check_failure http404 "OTLP/HTTP POST /v1/metrics to test/otel:4318 returned HTTP 404"
}

@test "a partial success with rejected spans fails" {
  check_failure partial "collector rejected part of the traces payload"
}

@test "refused items fail even when the call returned 200" {
  check_failure refused "collector refused 3 traces items"
}

@test "items accepted but never exported fail" {
  check_failure no_export "traces exported +0/3"
}

@test "items that no counter shows fail although the counters are above three" {
  check_failure no_accept "traces accepted +0/3"
}

@test "a debug log without this run marker fails" {
  check_failure no_log "not in logs of otel"
}

@test "self-telemetry that cannot be read fails" {
  check_failure self_down "collector self-telemetry on test/otel:8888 /metrics is unreachable"
}

@test "an unknown signal is refused before any request" {
  write_scenario "    signals: [logs]"
  check_failure ok "signals accepts traces and metrics, not 'logs'"
  [ ! -e "$D/signals" ]
}

# The stub proxy sleeps 60 s: only the cleanup kill ends it, and the final `wait` blocks on it.
@test "the kubectl proxy is stopped when the assert ends" {
  start=$SECONDS
  run bash "$ASSERTS/otlp-export.sh" "$D/scenario.yaml" 1
  (( SECONDS - start < 30 ))
  [ "$status" -eq 0 ]
  pid=$(head -n 1 "$D/pids")
  run kill -0 "$pid"
  [ "$status" -ne 0 ]
}

@test "a kubectl proxy that exits fails" {
  check_failure no_proxy "kubectl proxy exited"
}

@test "a namespace outside the product namespace is refused" {
  sed -i.bak 's/^    namespace: test$/    namespace: other/' "$D/scenario.yaml"
  check_failure ok "invalid namespace, service, port or deployment"
}
