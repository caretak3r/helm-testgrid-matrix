#!/usr/bin/env bash
# Shared helpers for the Envoy Gateway advanced HTTPRoute probes (filters, weighted split, timeout/retry).
# Source this file; it does not run anything.
# Receives: NAMESPACE, KUBE_CONTEXT, PROJECT_DIR (the smoke-script ABI).
: "${KUBE_CONTEXT:?}" "${PROJECT_DIR:?}" "${NAMESPACE:?}"
readonly FIXTURES="$PROJECT_DIR/chart-test/fixtures/gateway-api"
readonly GW_NS="${GW_NAMESPACE:-envoy-gateway-system}"
readonly GW_LABEL=gateway.envoyproxy.io/owning-gateway-name=sample-gw
readonly CLIENT="advanced-client-$$"

fail() { echo "FAIL: $*" >&2; echo "ASSERTION_RESULT: FAIL"; exit 1; }
kctl() { kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" "$@"; }
gw_ctl() { kubectl --context "$KUBE_CONTEXT" -n "$GW_NS" "$@"; }
cleanup() { kctl delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }

# apply_fixture <file>... : apply fixture files from chart-test/fixtures/gateway-api.
apply_fixture() {
  local f
  for f in "$@"; do kctl apply -f "$FIXTURES/$f" || fail "cannot apply fixture $f"; done
}

# wait_route <httproute>... : each route needs Accepted=True and ResolvedRefs=True from the envoy controller.
wait_route() {
  local route i
  for route in "$@"; do
    for ((i=1; i<=30; i++)); do
      kctl get httproute "$route" -o json 2>/dev/null |
        jq -e '[.status.parents[]? | select(.controllerName == "gateway.envoyproxy.io/gatewayclass-controller")
          | .conditions[] | select((.type == "Accepted" or .type == "ResolvedRefs") and .status == "True")]
          | length >= 2' >/dev/null && break
      [ "$i" -lt 30 ] || fail "HTTPRoute $route not Accepted and ResolvedRefs"
      sleep 4
    done
  done
}

# The listener reports Programmed before its envoy pod serves traffic, so also wait for the pod.
wait_dataplane() {
  local i
  for ((i=1; i<=30; i++)); do
    [ -n "$(gw_ctl get pod -l "$GW_LABEL" -o name)" ] && break
    [ "$i" -lt 30 ] || fail "no envoy data-plane pod for Gateway sample-gw"
    sleep 2
  done
  gw_ctl wait --for=condition=Ready pod -l "$GW_LABEL" --timeout=3m || fail "envoy data-plane pod not Ready"
}

# start_gateway <backend-fixture> <httproute>... : Gateway first, then backend + routes (staged apply),
# then data plane, curl client and GW_IP.
start_gateway() {
  local backend=$1
  shift
  apply_fixture envoy-gateway-advanced-gateway.yaml
  kctl wait --for=jsonpath='{.status.listeners[?(@.name=="http")].conditions[?(@.type=="Programmed")].status}'=True \
    gateway/sample-gw --timeout=5m || fail "Gateway sample-gw listener http not Programmed"
  apply_fixture "$backend"
  kctl wait --for=condition=Available deployment -l app.kubernetes.io/part-of=envoy-advanced --timeout=3m ||
    fail "backend deployment not Available"
  wait_route "$@"
  wait_dataplane
  GW_IP=$(gw_ctl get svc -l "$GW_LABEL" -o jsonpath='{.items[0].spec.clusterIP}')
  [ -n "$GW_IP" ] || fail "no envoy Service for Gateway sample-gw"
  kctl run "$CLIENT" --image=quay.io/curl/curl:8.20.0 --restart=Never --command -- sleep 900
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  kctl wait --for=condition=Ready "pod/$CLIENT" --timeout=5m || fail "curl client pod not Ready"
}

# gw_curl <curl args> : run curl in the client pod. Callers add the URL (http://$GW_IP/...).
gw_curl() { kctl exec "$CLIENT" -- curl -sS --max-time 20 "$@"; }

# wait_http <want-code> <curl args> : poll until the Gateway answers with the wanted status (data-plane warm-up, 2 min).
wait_http() {
  local want=$1 code i
  shift
  for ((i=1; i<=40; i++)); do
    code=$(gw_curl -o /dev/null -w '%{http_code}' "$@" 2>/dev/null) || code=none
    [ "$code" = "$want" ] && return 0
    sleep 3
  done
  fail "expected HTTP $want from the Gateway, last status $code"
}

# field <body> <key> : value of a key=value line in an echo-backend body.
field() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }

# expect <what> <actual> <wanted> : exact match.
expect() { [ "$2" = "$3" ] || fail "$1: expected '$3', got '$2'"; }
