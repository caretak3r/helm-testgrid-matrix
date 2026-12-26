#!/usr/bin/env bats
# Envoy Gateway advanced HTTPRoute probes (filters, weighted split, timeout/retry).
# kubectl is a stub that plays the Gateway: it answers the probe's curl calls from env switches.
setup() {
  set -o pipefail
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PROJECT_DIR="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT_DIR" ] || PROJECT_DIR="$ENGINE/../../../../examples/sample-product-chart"
  export PROJECT_DIR KUBE_CONTEXT=kind-probe NAMESPACE=sample
  export CALLS="$BATS_TEST_TMPDIR/calls" STATE="$BATS_TEST_TMPDIR/state"
  mkdir -p "$STATE" "$BATS_TEST_TMPDIR/bin"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  ASSERTS="$PROJECT_DIR/chart-test/assertions"
  SCEN="$PROJECT_DIR/chart-test/scenarios/gateway-api"

  cat > "$BATS_TEST_TMPDIR/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$CALLS"
[ "$1 $2" = "--context kind-probe" ] || exit 90
shift 2
if [ "$1" = -n ]; then shift 2; fi
case "$*" in
  "apply -f "*)
    [ -f "$3" ] || exit 1
    case "$3" in *envoy-gateway-retry-policy.yaml) touch "$STATE/policy" ;; esac ;;
  "wait "*|"run advanced-client-"*|"delete pod advanced-client-"*) ;;
  "get httproute "*" -o json")
    jq -n --arg a "${ROUTE_ACCEPTED-True}" '{status:{parents:[{controllerName:"gateway.envoyproxy.io/gatewayclass-controller",
      conditions:[{type:"Accepted",status:$a},{type:"ResolvedRefs",status:"True"}]}]}}' ;;
  "get pod -l gateway.envoyproxy.io/owning-gateway-name=sample-gw -o name") echo pod/envoy-sample-gw ;;
  "get svc -l gateway.envoyproxy.io/owning-gateway-name=sample-gw -o jsonpath={.items[0].spec.clusterIP}") echo 10.96.0.9 ;;
  "exec deployment/timeout-retry -- cat /tmp/c-"*) cat "$STATE/c-${5#/tmp/c-}" ;;
  "exec advanced-client-"*" -- curl "*)
    shift 4
    hdr="" out="" fmt=""
    while [ $# -gt 1 ]; do
      case "$1" in
        -H) hdr+="$2"$'\n'; shift ;;
        -o) out=$2; shift ;;
        -w) fmt=$2; shift ;;
      esac
      shift
    done
    path=${1#http://10.96.0.9}
    h() { printf '%s' "$hdr" | sed -n "s/^$1: //p"; }
    code=200 secs=0.01 body=""
    echo_body() { # host uri x-set x-add x-remove x-new
      printf 'host=%s\nuri=%s\nx-set=%s\nx-add=%s\nx-remove=%s\nx-new=%s\n' "$@"
    }
    case "$path" in
      /apiary*|/other*)
        if [ "${FAULT:-}" = leak ] && [ "$path" = /apiary ]; then
          body=$(echo_body "$(h Host)" /v2ary server "$(h x-add),added" "" created)
        else
          body=$(echo_body "$(h Host)" "$path" "$(h x-set)" "$(h x-add)" "$(h x-remove)" "")
        fi ;;
      /api*)
        uri=/v2${path#/api}
        [ "${FAULT:-}" != norewrite ] || uri=$path
        remove=''
        [ "${FAULT:-}" != noremove ] || remove=$(h x-remove)
        body=$(echo_body "$(h Host)" "$uri" server "$(h x-add),added" "$remove" created) ;;
      /host*)
        host=rewritten.example.test
        [ "${FAULT:-}" != nohost ] || host=$(h Host)
        body=$(echo_body "$host" "$path" "$(h x-set)" "$(h x-add)" "$(h x-remove)" "") ;;
      /split|/zero) ;;
      /split\?*|/zero\?*)
        n=${path##*-}; n=${n%]}
        v2=${V2:-200}
        [ "${path%%\?*}" != /zero ] || { n=${n:-200}; v2=${ZERO_V2:-0}; }
        v1=$((n - v2 - ${DROPPED:-0}))
        body=$(yes v1 | head -n "$v1"; yes v2 | head -n "$v2"; [ "${DROPPED:-0}" = 0 ] || yes 'upstream connect error' | head -n "$DROPPED") ;;
      "/cgi-bin/slow.cgi?delay=8")
        case "${TIMEOUT:-bound}" in
          bound) code=504 secs=3.01 ;;
          none) secs=8.02 ;;
          late) code=504 secs=9.00 ;;
        esac ;;
      /cgi-bin/slow.cgi*) ;;
      /cgi-bin/flaky.cgi*)
        key=${path#*key=}; key=${key%%&*}; fail=${path#*fail=}
        retries=0
        [ ! -f "$STATE/policy" ] || retries=${RETRIES:-3}
        attempts=$((fail < retries ? fail + 1 : retries + 1))
        [ "$fail" -lt "$attempts" ] || code=500
        echo "$attempts" > "$STATE/c-$key" ;;
      *) code=404 ;;
    esac
    if [ -n "$fmt" ]; then
      printf '%s' "$fmt" | sed "s/%{http_code}/$code/; s/%{time_total}/$secs/"
    else
      printf '%s\n' "$body"
    fi ;;
  *) echo "unexpected kubectl call $*" >&2; exit 99 ;;
esac
STUB
  printf '#!/bin/sh\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/sleep"
  chmod +x "$BATS_TEST_TMPDIR/bin/"*
}

# probe <script> [ENV=value ...]
probe() {
  local script=$1
  shift
  run env "$@" bash "$ASSERTS/$script.sh"
}

accept() {
  probe "$@"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L3"* && "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

# reject <script> <message> [ENV=value ...] : exit 1, the named message, no PASS line.
reject() {
  local script=$1 message=$2
  shift 2
  probe "$script" "$@"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: "*"$message"* && "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
}

@test "the three scenarios are live nightly envoy-gateway scenarios ending in an executable probe" {
  for id in filters weighted-split timeout-retry; do
    s="$SCEN/gateway-api-envoy-gateway-httproute-$id.yaml"
    yq -e '.cluster.provider == "kind" and .tier == "live" and .category == "gateway-api" and
      .integration == "envoy-gateway" and (.tags | contains(["nightly"])) and .asserts[-1].type == "smoke-script"' "$s"
    [ "$(yq '.id' "$s")" = "gateway-api-envoy-gateway-httproute-$id" ]
    [ "$(yq '.cluster.preinstall[0].version' "$s")" = v1.1.2 ]
    [ -x "$PROJECT_DIR/$(yq '.asserts[-1].path' "$s")" ]
  done
  # HTTPRoute rules[].timeouts is not in the v1.1.0 standard CRD: the timeout scenario needs the experimental one.
  yq -e '.cluster.preinstall[1].path | contains("/v1.1.0/experimental-install.yaml")' "$SCEN/gateway-api-envoy-gateway-httproute-timeout-retry.yaml"
}

@test "every fixture a probe applies exists and the policy fixture targets the retry route" {
  for f in envoy-gateway-advanced-gateway envoy-gateway-filters-backend envoy-gateway-split-backend \
    envoy-gateway-timeout-retry-backend envoy-gateway-retry-policy; do
    [ -f "$PROJECT_DIR/chart-test/fixtures/gateway-api/$f.yaml" ]
  done
  yq -e '.kind == "BackendTrafficPolicy" and .spec.targetRef.name == "retry-route" and .spec.retry.numRetries == 3' \
    "$PROJECT_DIR/chart-test/fixtures/gateway-api/envoy-gateway-retry-policy.yaml"
}

@test "filters probe passes when headers, path and host are rewritten and the controls are untouched" {
  accept envoy-gateway-httproute-filters
  [[ "$output" == *"PASS: /api headers and path rewritten"* && "$output" == *"PASS: unmatched paths are not modified"* ]]
}

@test "filters probe rejects a header that is not removed" {
  reject envoy-gateway-httproute-filters "/api x-remove" FAULT=noremove
}

@test "filters probe rejects a path that is not rewritten" {
  reject envoy-gateway-httproute-filters "/api uri" FAULT=norewrite
}

@test "filters probe rejects a host that is not rewritten" {
  reject envoy-gateway-httproute-filters "/host host" FAULT=nohost
}

@test "filters probe rejects a rewrite that leaks onto a path outside the rule" {
  reject envoy-gateway-httproute-filters "/apiary uri" FAULT=leak
}

@test "filters probe rejects a route that the controller does not accept" {
  reject envoy-gateway-httproute-filters "HTTPRoute filters-route not Accepted" ROUTE_ACCEPTED=False
}

@test "split probe passes on an 80/20 split and a zero weight with no traffic" {
  accept envoy-gateway-httproute-weighted-split
  [[ "$output" == *'ASSERTION_DETAIL: {"requests":1000,"v1":800,"v2":200}'* ]]
}

@test "split probe rejects a 50/50 split" {
  reject envoy-gateway-httproute-weighted-split "/split: v2 got 500 of 1000" V2=500
}

@test "split probe rejects a 90/10 split" {
  reject envoy-gateway-httproute-weighted-split "/split: v2 got 100 of 1000" V2=100
}

@test "split probe rejects a split where v2 gets no traffic" {
  reject envoy-gateway-httproute-weighted-split "v2 received no traffic" V2=0
}

@test "split probe rejects a zero-weight backend that still gets traffic" {
  reject envoy-gateway-httproute-weighted-split "/zero v2 requests" ZERO_V2=20
}

@test "split probe rejects requests that did not reach a backend" {
  reject envoy-gateway-httproute-weighted-split "/split answered requests" DROPPED=5
}

@test "timeout-retry probe passes on a 504 at the bound and retries counted at the backend" {
  accept envoy-gateway-httproute-timeout-retry
  [[ "$output" == *"PASS: 504 after 3.01s"* && "$output" == *"PASS: retries stop at numRetries 3"* ]]
  [ "$(cat "$STATE/c-none")" = 1 ] && [ "$(cat "$STATE/c-ok1")" = 3 ] && [ "$(cat "$STATE/c-exhaust")" = 4 ]
}

@test "timeout-retry probe rejects a slow request that is not cut at the timeout" {
  reject envoy-gateway-httproute-timeout-retry "delay=8 status" TIMEOUT=none
}

@test "timeout-retry probe rejects a 504 that arrives after the bound" {
  reject envoy-gateway-httproute-timeout-retry "delay=8 returned after 9.00s" TIMEOUT=late
}

@test "timeout-retry probe rejects a retry policy that retries too few times" {
  reject envoy-gateway-httproute-timeout-retry "backend requests (1 + numRetries 3)" RETRIES=2
}

@test "timeout-retry probe rejects a retry policy that never takes effect" {
  reject envoy-gateway-httproute-timeout-retry "fail=2 with numRetries 3" RETRIES=0
}
