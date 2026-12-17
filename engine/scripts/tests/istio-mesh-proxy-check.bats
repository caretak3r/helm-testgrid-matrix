#!/usr/bin/env bats
# The cert-manager-tls and telemetry-v2 probes must FAIL when a product pod has no istio-proxy,
# when no live pod exists, or when a kubectl read fails. kubectl and sleep are stubbed.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  ASSERTIONS="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/istio-mesh-proxy-XXXXXX")"
  mkdir -p "${WORK_DIR}/bin"
  export PATH="${WORK_DIR}/bin:${PATH}"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/sleeps"\n' "${WORK_DIR}" > "${WORK_DIR}/bin/sleep"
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
  *" get pods "*)
    if [ -n "\${STUB_LIST_FAILS:-}" ]; then
      printf 'Error from server (Forbidden): cannot list pods\nsecond line\n' >&2
      exit 1
    fi
    printf '%s' "\${STUB_PODS-old-pod sample-pod}" ;;
  *" get pod old-pod "*deletionTimestamp*) printf '2026-12-16T00:00:00Z' ;;
  *" get pod sample-pod "*)
    if [ -n "\${STUB_POD_READ_FAILS:-}" ]; then
      printf 'Error from server (NotFound): pod gone\n' >&2
      exit 1
    fi
    case "\$args" in
      *deletionTimestamp*) ;;
      *initContainers*) printf '%s' '$1' ;;
      *) printf 'app' ;;
    esac ;;
  *" get telemetry "*accessLogging*) printf 'envoy' ;;
  *" get telemetry "*) printf 'sample-telemetry' ;;
  *" get deploy "*"jsonpath"*) printf 'sample' ;;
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

@test "cert-manager-tls probe fails when the pod list is empty" {
  stub_kubectl 'istio-proxy'
  run env STUB_PODS= RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-cert-manager-tls.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Running pods found for release sample"* ]]
}

@test "cert-manager-tls probe fails when every product pod is terminating" {
  stub_kubectl 'istio-proxy'
  run env STUB_PODS=old-pod RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-cert-manager-tls.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no live (non-terminating) pods found for release sample"* ]]
}

@test "cert-manager-tls probe names the cause when the pod list call fails" {
  stub_kubectl 'istio-proxy'
  run env STUB_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-cert-manager-tls.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not list the pods of release sample in ns/sample: Error from server (Forbidden): cannot list pods"* ]]
  [[ "${output}" != *"second line"* ]]
}

@test "cert-manager-tls probe names the cause when a pod read fails" {
  stub_kubectl 'istio-proxy'
  run env STUB_PODS=sample-pod STUB_POD_READ_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-cert-manager-tls.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not read pod sample-pod in ns/sample: Error from server (NotFound): pod gone"* ]]
}

@test "telemetry-v2 probe fails when the pod list is empty" {
  stub_kubectl 'istio-proxy'
  run env STUB_PODS= RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-telemetry-v2.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Running pods found for release sample"* ]]
}

@test "telemetry-v2 probe fails when every product pod is terminating" {
  stub_kubectl 'istio-proxy'
  run env STUB_PODS=old-pod RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-telemetry-v2.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no live (non-terminating) pods found for release sample"* ]]
}

@test "telemetry-v2 probe names the cause when the pod list call fails" {
  stub_kubectl 'istio-proxy'
  run env STUB_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-telemetry-v2.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not list the pods of release sample in ns/sample: Error from server (Forbidden): cannot list pods"* ]]
  [[ "${output}" != *"second line"* ]]
}

@test "telemetry-v2 probe names the cause when a pod read fails" {
  stub_kubectl 'istio-proxy'
  run env STUB_PODS=sample-pod STUB_POD_READ_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-telemetry-v2.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not read pod sample-pod in ns/sample: Error from server (NotFound): pod gone"* ]]
}

@test "telemetry-v2 probe does not sleep after the last failed attempt" {
  stub_kubectl 'istio-proxy'
  run env RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${ASSERTIONS}/istio-telemetry-v2.sh"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"istio_requests_total absent from istio-proxy on sample-pod after 10 attempts"* ]]
  [ "$(wc -l < "${WORK_DIR}/sleeps" | tr -d ' ')" -eq 9 ]
}
