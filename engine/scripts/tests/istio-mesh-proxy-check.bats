#!/usr/bin/env bats
# The cert-manager-tls and telemetry-v2 probes must FAIL when a product pod has no istio-proxy.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  ASSERTIONS="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/istio-mesh-proxy-XXXXXX")"
  mkdir -p "${WORK_DIR}/bin"
  export PATH="${WORK_DIR}/bin:${PATH}"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${WORK_DIR}/bin/sleep"
  chmod +x "${WORK_DIR}/bin/sleep"
}

teardown() {
  rm -rf "${WORK_DIR}"
}

# $1 = container names the stub reports for the product pod's initContainers
stub_kubectl() {
  cat > "${WORK_DIR}/bin/kubectl" <<STUB
#!/usr/bin/env bash
args=" \$* "
case "\$args" in
  *" get pods "*) printf 'old-pod sample-pod' ;;
  *" get pod old-pod "*deletionTimestamp*) printf '2026-12-16T00:00:00Z' ;;
  *" get pod sample-pod "*deletionTimestamp*) ;;
  *" get telemetry "*accessLogging*) printf 'envoy' ;;
  *" get telemetry "*) printf 'sample-telemetry' ;;
  *" get deploy "*"jsonpath"*) printf 'sample' ;;
  *" get pod sample-pod "*"initContainers"*) printf '%s' '$1' ;;
  *" get pod sample-pod "*) printf 'app' ;;
esac
exit 0
STUB
  chmod +x "${WORK_DIR}/bin/kubectl"
}

@test "cert-manager-tls probe fails when the product pod has no istio-proxy" {
  stub_kubectl ''
  run env RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-cert-manager-tls.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Pod sample-pod missing istio-proxy sidecar"* ]]
}

@test "cert-manager-tls probe passes the sidecar check when istio-proxy is a native sidecar" {
  stub_kubectl 'istio-proxy'
  run env RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-cert-manager-tls.sh"
  [[ "${output}" == *"PASS: every Running product pod has istio-proxy"* ]]
}

@test "telemetry-v2 probe fails when the product pod has no istio-proxy" {
  stub_kubectl ''
  run env RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-telemetry-v2.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Pod sample-pod missing istio-proxy sidecar"* ]]
}

@test "telemetry-v2 probe fails when istio_requests_total never appears" {
  stub_kubectl 'istio-proxy'
  run env RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-telemetry-v2.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"istio_requests_total absent from istio-proxy"* ]]
}
