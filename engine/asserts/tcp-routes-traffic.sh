#!/usr/bin/env bash
# DEPTH: L3
# Send one fresh line over raw TCP. Require the backend prefix and the same line.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=./lib/gateway-protocol.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/gateway-protocol.sh"

[[ -n ${KUBE_CONTEXT:-} ]] || route_fail "set KUBE_CONTEXT to the test cluster"

route_probe() {
  local proxy=$1 port=$2 prefix=$4 token="probe-$$-$RANDOM-$RANDOM" reply
  # shellcheck disable=SC2016  # The pod's sh expands the positional parameters.
  reply=$(route_client busybox:1.36 --command -- sh -ec \
    'printf "%s\n" "$3" | timeout 10 nc -w 8 "$1" "$2"' sh "$proxy" "$port" "$token") || return 1
  [[ "$reply" == "$prefix$token" ]]
}

route_main tcproute TCP "$@"
