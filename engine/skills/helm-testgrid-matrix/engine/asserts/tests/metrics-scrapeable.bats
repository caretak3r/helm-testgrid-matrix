#!/usr/bin/env bats
# The kubectl stub serves `kubectl proxy`. The curl stub plays the Service: CASE picks
# the reply, from a good Prometheus text body to HTTP errors and non-metrics bodies.
setup() {
  ASSERTS="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export D="$BATS_TEST_TMPDIR" KUBE_CONTEXT=kind-isolated NAMESPACE=test
  export PATH="$D:$PATH"
  write_scenario "[nginx_up, nginx_http_requests_total]"

  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ "$1 $2" == "--context kind-isolated" ]] || exit 10
[[ $3 == proxy ]] || exit 11
[[ ${CASE:-} != no_proxy ]] || exit 1
echo "$$" >> "$D/pids"
echo 'Starting to serve on 127.0.0.1:32101'
exec /bin/sleep 60
STUB
  cat > "$D/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$$" >> "$D/pids"
out= hdr=
while (($#)); do
  case $1 in -o) out=$2; shift ;; -D) hdr=$2; shift ;; esac
  url=$1; shift
done
[[ $url == 'http://127.0.0.1:32101/api/v1/namespaces/test/services/web:metrics/proxy/metrics' ]] || exit 21
echo "$url" >> "$D/urls"
ctype='text/plain; version=0.0.4; charset=utf-8'
code=200
body='# HELP nginx_up Status of the last metric scrape
# TYPE nginx_up gauge
nginx_up 1
# TYPE nginx_http_requests_total counter
nginx_http_requests_total 12
nginx_connections_active{pod="web-1"} 2'
case ${CASE:-} in
  http500) code=500; body='upstream error' ;;
  http404) code=404 ;;
  html) ctype='text/html' ;;
  openmetrics) ctype='application/openmetrics-text; version=1.0.0'
    body='# TYPE nginx_up gauge
nginx_up 1.5e+00 1735000000
nginx_http_requests_total +Inf
nginx_nan NaN
# EOF' ;;
  not_metrics) body='<html><body>welcome to nginx</body></html>' ;;
  bad_value) body='nginx_up one
nginx_http_requests_total 12' ;;
  missing) body='nginx_up 1
nginx_other 3' ;;
  prefix_only) body='nginx_up_total 1
nginx_http_requests_total_bucket 2' ;;
  comments_only) body='# HELP nginx_up x
# TYPE nginx_up gauge' ;;
esac
printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\n\r\n' "$code" "$ctype" > "$hdr"
printf '%s\n' "$body" > "$out"
echo "$code"
STUB
  chmod +x "$D/kubectl" "$D/curl"
  printf '#!/bin/bash\nexec /bin/sleep 0.1\n' > "$D/sleep"
  chmod +x "$D/sleep"
}

write_scenario() {
  cat > "$D/scenario.yaml" <<YAML
id: metrics
cluster:
  provider: kind
product:
  chart: chart/
  release: shop
  namespace: test
asserts:
  - type: pods-ready
    namespace: test
  - type: metrics-scrapeable
    namespace: test
    service: web
    port: metrics
    metrics: ${1}
    timeout: 1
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
  CASE="$1" run bash "$ASSERTS/metrics-scrapeable.sh" "$D/scenario.yaml" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* && "$output" != *"ASSERTION_RESULT: PASS"* ]]
  [[ "$output" == *"$2"* ]]
}

@test "metrics-scrapeable is executable, carries DEPTH L3 and is registered at L3" {
  [ -x "$ASSERTS/metrics-scrapeable.sh" ]
  grep -q '^# DEPTH: L3$' "$ASSERTS/metrics-scrapeable.sh"
  grep -q '^metrics-scrapeable: L3$' "$ASSERTS/registry.yaml"
}

@test "a valid Prometheus text reply with every wanted metric passes" {
  run bash "$ASSERTS/metrics-scrapeable.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *'ASSERTION_DETAIL: {"service":"test/web:metrics","path":"/metrics","samples":3,'* ]]
  [[ "${lines[-1]}" == "ASSERTION_RESULT: PASS" ]]
}

@test "OpenMetrics content type, timestamps, Inf and NaN values pass" {
  CASE=openmetrics run bash "$ASSERTS/metrics-scrapeable.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" == "ASSERTION_RESULT: PASS" ]]
}

@test "the scrape goes through the Service proxy URL on the named port" {
  run bash "$ASSERTS/metrics-scrapeable.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [ "$(cat "$D/urls")" = 'http://127.0.0.1:32101/api/v1/namespaces/test/services/web:metrics/proxy/metrics' ]
}

@test "HTTP 500 fails and names the code" {
  check_failure http500 "returned HTTP 500"
}

@test "HTTP 404 with a valid metrics body still fails" {
  check_failure http404 "returned HTTP 404"
}

@test "a Content-Type that is not Prometheus text fails" {
  check_failure html "Content-Type 'text/html'"
}

@test "an HTML body served as text/plain fails as not Prometheus text" {
  check_failure not_metrics "is not Prometheus text format; first bad line: 1:<html>"
}

@test "a sample line with a non-numeric value fails" {
  check_failure bad_value "first bad line: 1:nginx_up one"
}

@test "a missing metric fails and names it" {
  check_failure missing "metrics missing from /metrics on web: nginx_http_requests_total"
}

@test "a metric name that only has the wanted name as a prefix does not count" {
  check_failure prefix_only "metrics missing from /metrics on web: nginx_up nginx_http_requests_total"
}

@test "a reply of comments only fails as having no samples" {
  check_failure comments_only "returned no samples"
}

@test "an empty metrics list fails" {
  write_scenario "[]"
  check_failure ok "metrics must list at least one metric name"
}

@test "a metric name with shell syntax is refused" {
  write_scenario '["nginx_up;id"]'
  check_failure ok "invalid metric name"
}

@test "a namespace outside the product namespace is refused" {
  sed -i.bak '0,/namespace: test/! s/    namespace: test/    namespace: other/' "$D/scenario.yaml"
  check_failure ok "invalid namespace, service or port"
}

@test "a kubectl proxy that exits fails" {
  check_failure no_proxy "kubectl proxy exited"
}

@test "no cluster context fails before any request" {
  KUBE_CONTEXT= CASE=ok run bash "$ASSERTS/metrics-scrapeable.sh" "$D/scenario.yaml" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"set KUBE_CONTEXT"* ]]
  [ ! -e "$D/urls" ]
}
