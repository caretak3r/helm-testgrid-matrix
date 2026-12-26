#!/usr/bin/env bash
# Envoy Gateway HTTPRoute timeout and retry probe (L3).
# Timeout: rule timeouts.request is 3s. /cgi-bin/slow.cgi?delay=8 must answer 504
#   in less than the 8 s the backend sleeps; delay=0 and delay=1 must answer 200.
# Retry: the backend fails the first <fail> requests of a key with 500 and counts every
#   request it receives. Envoy Gateway has no standard HTTPRoute retry, so a
#   BackendTrafficPolicy (numRetries 3 on 500) is attached to retry-route.
#   no policy              fail=1: client gets 500, backend saw 1 request
#   policy, fail=2         client gets 200, backend saw 3 requests (2 failures + 1 success)
#   policy, fail=9         client gets 500, backend saw 4 requests (1 + numRetries 3)
# Receives: NAMESPACE, KUBE_CONTEXT, PROJECT_DIR
set -euo pipefail
# shellcheck source=envoy-gateway-advanced-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/envoy-gateway-advanced-lib.sh"

start_gateway envoy-gateway-timeout-retry-backend.yaml timeout-route retry-route
wait_http 200 "http://$GW_IP/cgi-bin/slow.cgi?delay=0"

# call <path> : prints "<status> <seconds>".
call() { gw_curl -o /dev/null -w '%{http_code} %{time_total}' "http://$GW_IP$1"; }
# seen <key> : requests the backend received for a flaky key.
seen() { kctl exec deployment/timeout-retry -- cat "/tmp/c-$1"; }

echo "==> Timeout: 3s route bound against a backend that sleeps 8s"
read -r code _ <<<"$(call '/cgi-bin/slow.cgi?delay=1')"
expect "delay=1 status (under the bound)" "$code" 200
read -r code secs <<<"$(call '/cgi-bin/slow.cgi?delay=8')"
expect "delay=8 status (over the bound)" "$code" 504
awk -v s="$secs" 'BEGIN { exit !(s >= 2.5 && s < 6) }' || fail "delay=8 returned after ${secs}s, expected the 3s timeout (2.5 <= t < 6)"
echo "PASS: 504 after ${secs}s, bound 3s, backend sleep 8s"

echo "==> Retry: no policy yet, the first 500 reaches the client"
read -r code _ <<<"$(call '/cgi-bin/flaky.cgi?key=none&fail=1')"
expect "no-policy status" "$code" 500
expect "no-policy backend requests" "$(seen none)" 1
echo "PASS: no retry without a policy"

echo "==> Retry: apply BackendTrafficPolicy (numRetries 3 on 500)"
apply_fixture envoy-gateway-retry-policy.yaml
# The policy reaches envoy after a short delay. Poll for the exact outcome; each try uses a new key.
for ((i=1; i<=20; i++)); do
  read -r code _ <<<"$(call "/cgi-bin/flaky.cgi?key=ok$i&fail=2")"
  [ "$code" = 200 ] && [ "$(seen "ok$i")" = 3 ] && break
  [ "$i" -lt 20 ] || fail "fail=2 with numRetries 3: expected 200 after 3 backend requests, got $code after $(seen "ok$i")"
  sleep 3
done
echo "PASS: 2 failures retried, success on the 3rd request"
read -r code _ <<<"$(call '/cgi-bin/flaky.cgi?key=exhaust&fail=9')"
expect "retries exhausted status" "$code" 500
expect "retries exhausted backend requests (1 + numRetries 3)" "$(seen exhaust)" 4
echo "PASS: retries stop at numRetries 3"

echo "ASSERTION_DEPTH: L3"
echo "ASSERTION_RESULT: PASS"
