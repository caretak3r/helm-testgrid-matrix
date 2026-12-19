#!/usr/bin/env bash
# DEPTH: L3
# Require an exact application service in a successful gRPC reflection RPC.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=./lib/gateway-protocol.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/gateway-protocol.sh"

[[ -n ${KUBE_CONTEXT:-} ]] || route_fail "set KUBE_CONTEXT to the test cluster"

route_probe() {
  local proxy=$1 port=$2 authority=$3 expected_service=$4 services
  services=$(route_client fullstorydev/grpcurl:v1.9.1 -- -max-time 10 -plaintext \
    -authority "$authority" "$proxy:$port" list) || return 1
  grep -Fxq -- "$expected_service" <<< "$services"
}

route_main grpcroute HTTP "$@"
