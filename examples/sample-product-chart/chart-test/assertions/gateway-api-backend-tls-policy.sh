#!/usr/bin/env bash
# Check server-authenticated TLS from the Gateway to the sample Pod.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=./gateway-backend-lib.sh
source "$(dirname "$0")/gateway-backend-lib.sh"
[ "$NAMESPACE/$RELEASE" = sample/sample ] || fail "expected sample in sample"

created_file=false
created_ca=false
created_policy=false
app() { kctl exec deployment/sample -c app -- "$@"; }
cleanup() {
  if [ "$created_policy" = true ]; then
    kctl delete backendtlspolicy product --ignore-not-found || echo "WARN: policy cleanup failed" >&2
  fi
  if [ "$created_ca" = true ]; then
    kctl delete configmap backend-ca --ignore-not-found || echo "WARN: CA cleanup failed" >&2
  fi
  if [ "$created_file" = true ]; then
    app sh -c 'rm -f "/usr/share/nginx/html/$1"' sh "$NGF_CLIENT" || echo "WARN: file cleanup failed" >&2
  fi
  kctl delete pod "$NGF_CLIENT" --ignore-not-found --wait=false || echo "WARN: client cleanup failed" >&2
}

wait_policy() {
  local host=$1 i
  for ((i=1; i<=NGF_ATTEMPTS; i++)); do
    if kctl get backendtlspolicy product -o json |
      jq -e --arg c "$NGF_CONTROLLER" --arg host "$host" --arg ns "$NAMESPACE" '
        .metadata.generation as $gen | select($gen > 0 and .spec.validation.hostname == $host) |
        any(.status.ancestors[]?;
          .controllerName == $c and (.ancestorRef.kind // "Gateway") == "Gateway" and
          .ancestorRef.name == "edge" and (.ancestorRef.namespace // $ns) == $ns and
          any(.conditions[]?; .observedGeneration == $gen and .type == "Accepted" and .status == "True"))
      ' >/dev/null; then
      echo "PASS: NGF accepted BackendTLSPolicy for $host"
      return
    fi
    sleep 2
  done
  fail "no current NGF acceptance for BackendTLSPolicy hostname $host"
}

start_client sample
wait_route True
# The product Service exposes only port 443. Request a fresh file so that
# neither a default page nor a cached response can satisfy the check.
app sh -c 'set -C; printf "%s" "$1" > "/usr/share/nginx/html/$1"' sh "$NGF_CLIENT"
created_file=true
expect_http plaintext "$NGF_CLIENT" 400 "$NGF_CLIENT"

# Only the public issuer certificate leaves the product Pod.
ca=$(app cat /etc/tls/ca.crt)
[[ "$ca" == '-----BEGIN CERTIFICATE-----'*'-----END CERTIFICATE-----' ]] || fail "missing issuer certificate"
kctl create configmap backend-ca --from-literal=ca.crt="$ca"
created_ca=true
kctl create -f "$PROJECT_DIR/chart-test/fixtures/gateway-api/backend-tls-policy.yaml"
created_policy=true
wait_policy sample.sample.svc.cluster.local
expect_http trusted "$NGF_CLIENT" 200 "$NGF_CLIENT"

# Keep the same trust anchor, backend and route. Only change the expected SAN.
kctl patch backendtlspolicy product --type=merge -p '{"spec":{"validation":{"hostname":"wrong.example.test"}}}'
wait_policy wrong.example.test
expect_http mismatch "$NGF_CLIENT" 502 "$NGF_CLIENT"
kctl patch backendtlspolicy product --type=merge -p '{"spec":{"validation":{"hostname":"sample.sample.svc.cluster.local"}}}'
wait_policy sample.sample.svc.cluster.local
expect_http restored "$NGF_CLIENT" 200 "$NGF_CLIENT"
echo "ASSERTION_DEPTH: L3"
