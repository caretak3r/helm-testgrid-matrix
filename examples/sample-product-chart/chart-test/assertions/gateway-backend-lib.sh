#!/usr/bin/env bash
# Shared NGF checks for the two sample backend scenarios.
: "${KUBE_CONTEXT:?}" "${PROJECT_DIR:?}" "${NAMESPACE:?}" "${RELEASE:?}"
readonly NGF_ATTEMPTS=${NGF_BACKEND_ATTEMPTS:-40}
# Polls are 2 s apart. Find bound 20 s, Ready bound 2 min, connect-retry bound 30 s.
readonly NGF_DATAPLANE_FIND_ATTEMPTS=${NGF_DATAPLANE_FIND_ATTEMPTS:-10}
readonly NGF_DATAPLANE_ATTEMPTS=${NGF_DATAPLANE_ATTEMPTS:-60}
readonly NGF_CONNECT_ATTEMPTS=${NGF_CONNECT_ATTEMPTS:-15}
readonly NGF_CLIENT="backend-$$-$RANDOM"
readonly NGF_CONTROLLER=gateway.nginx.org/nginx-gateway-controller
fail() { echo "FAIL: $*" >&2; exit 1; }
kctl() { kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" "$@"; }
edge_ctl() { kubectl --context "$KUBE_CONTEXT" -n "$edge_ns" "$@"; }

# Programmed only means the controller accepted the Gateway: its data-plane pod can still be starting.
# No pod after the find bound is not an error: some controllers serve from a shared deployment.
wait_dataplane() {
  local i state
  for ((i=1; i<=NGF_DATAPLANE_ATTEMPTS; i++)); do
    state=$(edge_ctl get pods -l gateway.networking.k8s.io/gateway-name=edge -o json |
      jq -er '[.items[] | select(.metadata.deletionTimestamp | not)] |
        if length == 0 then "none"
        elif all(.[]; any(.status.conditions[]?; .type == "Ready" and .status == "True")) then "ready"
        else "starting" end') || fail "cannot list data-plane pods for Gateway edge"
    case "$state" in
      ready) echo "PASS: data plane for Gateway edge is Ready"; return ;;
      none) if ((i >= NGF_DATAPLANE_FIND_ATTEMPTS)); then
          echo "NOTE: no data-plane pod for Gateway edge, relying on request retry"
          return
        fi ;;
    esac
    sleep 2
  done
  fail "data plane for Gateway edge not Ready after $NGF_DATAPLANE_ATTEMPTS polls"
}

start_client() {
  edge_ns=$1
  edge_ctl wait --for=condition=Programmed gateway/edge --timeout=3m
  wait_dataplane
  service=$(edge_ctl get service -l gateway.networking.k8s.io/gateway-name=edge -o json |
    jq -er '.items | select(length == 1) | .[0] | select(any(.spec.ports[]; .port == 80)) |
      .metadata.name | select(type == "string" and length > 0)') || fail "expected one NGF Service on port 80"
  kctl run "$NGF_CLIENT" --image=quay.io/curl/curl:8.20.0 --restart=Never --command -- sleep 900
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  kctl wait --for=condition=Ready "pod/$NGF_CLIENT" --timeout=2m
}

# Only credit the current generation from this controller and this Gateway.
wait_route() {
  local resolved=$1 i
  for ((i=1; i<=NGF_ATTEMPTS; i++)); do
    if edge_ctl get httproute product -o json |
      jq -e --arg c "$NGF_CONTROLLER" --arg ns "$edge_ns" --arg resolved "$resolved" '
        .metadata.generation as $gen | select($gen > 0) |
        any(.status.parents[]?;
          .controllerName == $c and .parentRef.name == "edge" and
          (.parentRef.namespace // $ns) == $ns and (.parentRef.kind // "Gateway") == "Gateway" and
          any(.conditions[]?; .observedGeneration == $gen and .type == "Accepted" and .status == "True") and
          any(.conditions[]?; .observedGeneration == $gen and .type == "ResolvedRefs" and
            .status == $resolved and ($resolved == "True" or .reason == "RefNotPermitted")))
      ' >/dev/null; then
      echo "PASS: HTTPRoute Accepted, ResolvedRefs=$resolved"
      return
    fi
    sleep 2
  done
  fail "expected NGF to accept HTTPRoute product with ResolvedRefs=$resolved (RefNotPermitted for denial)"
}

# Each request uses HTTP to the same Gateway. Only the backend policy changes.
# Do not count an exec error, timeout or missing response as a denial.
expect_http() {
  local phase=$1 path=$2 want=$3 product=$4 raw code=none body i c rc
  for ((i=1; i<=NGF_ATTEMPTS; i++)); do
    # curl exit 7 = connect failed: the data plane may still be starting. Any other exit is a real failure.
    for ((c=1; c<=NGF_CONNECT_ATTEMPTS; c++)); do
      rc=0
      raw=$(kctl exec "$NGF_CLIENT" -- curl -sS --max-time 8 --noproxy '*' \
        -H 'Host: product.example.test' -w '\n%{http_code}' "http://$service.$edge_ns.svc/$path") || rc=$?
      [ "$rc" -eq 7 ] || break
      sleep 2
    done
    [ "$rc" -eq 0 ] || fail "$phase request failed (curl exit $rc)"
    [[ "$raw" == *$'\n'* ]] || fail "$phase missing HTTP status"
    code=${raw##*$'\n'}
    body=${raw%$'\n'*}
    body=${body%$'\n'}
    if [ "$code" = "$want" ]; then
      if [ "$want" = 200 ]; then
        [ "$body" = "$product" ] || fail "$phase returned the wrong product body"
      else
        [[ "$body" != *"$product"* ]] || fail "$phase exposed the product body"
        if [ "$want" = 400 ]; then
          [[ "$body" == *"The plain HTTP request was sent to HTTPS port"* ]] || fail "unexpected HTTP 400"
        fi
      fi
      echo "PASS: $phase HTTP $code"
      return
    fi
    if [[ "$phase" == denied || "$phase" == plaintext ]]; then
      [[ "$code" != 2?? && "$body" != *"$product"* ]] || fail "$phase allowed product access"
    fi
    sleep 2
  done
  fail "$phase expected HTTP $want, got $code"
}
