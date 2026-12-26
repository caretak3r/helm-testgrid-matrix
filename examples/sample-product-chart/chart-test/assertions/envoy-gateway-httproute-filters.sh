#!/usr/bin/env bash
# Envoy Gateway HTTPRoute filters probe (L3).
# Proves with an echo backend what the backend receives:
#   /api/...    RequestHeaderModifier set/add/remove and URLRewrite ReplacePrefixMatch /api -> /v2
#   /host/...   URLRewrite hostname -> rewritten.example.test
#   /other, /apiary   no filter applies: path, host and headers arrive unchanged.
# Receives: NAMESPACE, KUBE_CONTEXT, PROJECT_DIR
set -euo pipefail
# shellcheck source=envoy-gateway-advanced-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/envoy-gateway-advanced-lib.sh"

start_gateway envoy-gateway-filters-backend.yaml filters-route
wait_http 200 -H 'Host: echo.example.test' "http://$GW_IP/other"

# echo_get <path> : GET with the three headers the rules touch; prints the echo body.
echo_get() {
  gw_curl -H 'Host: echo.example.test' -H 'x-set: client' -H 'x-add: client' -H 'x-remove: client' "http://$GW_IP$1"
}

echo "==> /api: header set/add/remove and prefix rewrite"
body=$(echo_get '/api/items?q=1')
expect "/api uri (prefix /api replaced by /v2)" "$(field "$body" uri)" '/v2/items?q=1'
expect "/api x-set (set overwrites the client value)" "$(field "$body" x-set)" server
expect "/api x-new (set creates the header)" "$(field "$body" x-new)" created
expect "/api x-remove (header removed)" "$(field "$body" x-remove)" ''
case "$(field "$body" x-add)" in
  *client*added*|*added*client*) ;;
  *) fail "/api x-add: expected the client value and 'added', got '$(field "$body" x-add)'" ;;
esac
expect "/api host (this rule does not rewrite the host)" "$(field "$body" host)" echo.example.test
echo "PASS: /api headers and path rewritten"

echo "==> /host: hostname rewrite"
body=$(echo_get '/host/ping')
expect "/host host" "$(field "$body" host)" rewritten.example.test
expect "/host uri (path unchanged)" "$(field "$body" uri)" /host/ping
expect "/host x-set (header rule of /api does not apply)" "$(field "$body" x-set)" client
echo "PASS: host rewritten"

echo "==> Negative: paths that match no filter rule"
for path in /other/path /apiary; do
  body=$(echo_get "$path")
  expect "$path uri" "$(field "$body" uri)" "$path"
  expect "$path host" "$(field "$body" host)" echo.example.test
  expect "$path x-set" "$(field "$body" x-set)" client
  expect "$path x-remove" "$(field "$body" x-remove)" client
  expect "$path x-new" "$(field "$body" x-new)" ''
done
echo "PASS: unmatched paths are not modified"

echo "ASSERTION_DEPTH: L3"
echo "ASSERTION_RESULT: PASS"
