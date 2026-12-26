#!/usr/bin/env bash
# DEPTH: L3
# Compare the public leaf served directly and through the Gateway. Keep SNI
# and the HTTP Host fixed while switching the TCP destination. No Secret read.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=./lib/gateway-protocol.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/gateway-protocol.sh"

[[ -n ${KUBE_CONTEXT:-} ]] || route_fail "set KUBE_CONTEXT to the test cluster"

route_probe() {
  local proxy=$1 port=$2 sni=$3 backend_dns=$5 backend_port=$6 result
  # shellcheck disable=SC2016  # The pod's sh expands the positional parameters.
  result=$(route_client quay.io/curl/curl:8.20.0 --command -- sh -ec '
    fetch() {
      curl -ksS --noproxy "*" --max-time 8 --connect-to "::$1:$2" \
        -o /dev/null -w "%{http_code}\\n%{certs}" "https://$3/"
    }
    leaf() {
      response=$(fetch "$@") || return 1
      [ "$(printf "%s\n" "$response" | head -n 1)" = 200 ] || return 1
      printf "%s\n" "$response" | sed -n "/BEGIN CERTIFICATE/,/END CERTIFICATE/{p; /END CERTIFICATE/q;}"
    }
    direct=$(leaf "$4" "$5" "$3")
    routed=$(leaf "$1" "$2" "$3")
    case "$direct" in *"-----BEGIN CERTIFICATE-----"*"-----END CERTIFICATE-----") ;; *) exit 1 ;; esac
    [ "$direct" = "$routed" ]
    # Only a TLS handshake error counts. A timeout or DNS failure proves nothing.
    if fetch "$1" "$2" unmatched.invalid >/dev/null 2>&1; then exit 1; else [ "$?" -eq 35 ]; fi
    echo passthrough
  ' sh "$proxy" "$port" "$sni" "$backend_dns" "$backend_port") || return 1
  [[ "$result" == passthrough ]]
}

route_main tlsroute TLS "$@"
