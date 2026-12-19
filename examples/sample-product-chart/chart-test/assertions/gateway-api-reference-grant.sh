#!/usr/bin/env bash
# Cross-namespace routing before, during and after a narrowly scoped grant.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=./gateway-backend-lib.sh
source "$(dirname "$0")/gateway-backend-lib.sh"
[ "$NAMESPACE/$RELEASE" = sample-grant/sample ] || fail "expected sample in sample-grant"

granted=false
cleanup() {
  if [ "$granted" = true ]; then
    kctl delete referencegrant allow-product --ignore-not-found || echo "WARN: grant cleanup failed" >&2
  fi
  kctl delete pod "$NGF_CLIENT" --ignore-not-found --wait=false || echo "WARN: client cleanup failed" >&2
}

start_client grant-edge
product="catalog-api ok routed-by=grant-edge"
wait_route False
expect_http denied api 500 "$product"

# create fails on collision. Never replace or remove an existing grant.
kctl create -f "$PROJECT_DIR/chart-test/fixtures/gateway-api/reference-grant.yaml" || fail "cannot create ReferenceGrant"
granted=true
wait_route True
expect_http granted api 200 "$product"

kctl delete referencegrant allow-product
granted=false
wait_route False
expect_http revoked api 500 "$product"
echo "ASSERTION_DEPTH: L3"
