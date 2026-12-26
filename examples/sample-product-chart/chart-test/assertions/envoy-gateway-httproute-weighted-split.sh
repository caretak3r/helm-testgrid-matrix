#!/usr/bin/env bash
# Envoy Gateway HTTPRoute weighted backendRefs probe (L3).
# /split sends 80% to v1 and 20% to v2; /zero gives v2 weight 0.
#
# Sample size. Worst case is a random pick per request: v2 ~ Binomial(N=1000, p=0.2),
# mean 200, sd 12.6. The accepted window 135..265 is +-5.1 sd, so a correct
# 80/20 split fails with probability about 3e-7. A wrong split fails: 50/50 has
# mean 500, 90/10 has mean 100 (3.7 sd below 135; it passes about 2 times in
# 10000), 70/30 has mean 300 (it passes about 8 times in 1000: this probe does not
# tell 70/30 from 80/20 under a random pick).
# Envoy Gateway v1.1.2 in fact picks by weighted round robin (v1 v1 v1 v1 v2 ...):
# v2 was 199 or 200 of 1000 in every run (7 runs).
# Receives: NAMESPACE, KUBE_CONTEXT, PROJECT_DIR
set -euo pipefail
# shellcheck source=envoy-gateway-advanced-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/envoy-gateway-advanced-lib.sh"

readonly N=1000 V2_MIN=135 V2_MAX=265 ZERO_N=200

start_gateway envoy-gateway-split-backend.yaml split-route
wait_http 200 -H 'Host: split.example.test' "http://$GW_IP/split"

# split_counts <path> <n> : one curl, n requests (URL globbing); sets v1, v2 and checks that all n got a clean answer.
split_counts() {
  local body
  body=$(gw_curl -H 'Host: split.example.test' "http://$GW_IP$1?[1-$2]")
  v1=$(printf '%s\n' "$body" | grep -c '^v1$' || true)
  v2=$(printf '%s\n' "$body" | grep -c '^v2$' || true)
  expect "$1 answered requests (v1+v2)" "$((v1 + v2))" "$2"
}

echo "==> /split: 80/20 over $N requests"
split_counts /split "$N"
echo "v1=$v1 v2=$v2 (v2 window $V2_MIN..$V2_MAX)"
[ "$v2" -gt 0 ] || fail "/split: v2 received no traffic"
{ [ "$v2" -ge "$V2_MIN" ] && [ "$v2" -le "$V2_MAX" ]; } || fail "/split: v2 got $v2 of $N requests, expected $V2_MIN..$V2_MAX (20%)"
echo "PASS: both backends received traffic, v2 share $v2/$N"
split_v1=$v1 split_v2=$v2

echo "==> /zero: weight 0 sends nothing to v2"
split_counts /zero "$ZERO_N"
expect "/zero v2 requests" "$v2" 0
expect "/zero v1 requests" "$v1" "$ZERO_N"
echo "PASS: weight 0 backend got no traffic"

echo "ASSERTION_DEPTH: L3"
echo "ASSERTION_RESULT: PASS"
echo "ASSERTION_DETAIL: {\"requests\":$N,\"v1\":$split_v1,\"v2\":$split_v2}"
