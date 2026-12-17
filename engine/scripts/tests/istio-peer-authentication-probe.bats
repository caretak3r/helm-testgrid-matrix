#!/usr/bin/env bats

# The peer-authentication probe must fail when the product pod has no istio-proxy.
# kubectl is stubbed; PODS_CONTAINERS is what the stub reports for the product pod.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/istio-peer-authentication.sh"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/istio-peer-auth-XXXXXX")"
  mkdir -p "${WORK_DIR}/bin"
  export PATH="${WORK_DIR}/bin:${PATH}"

  cat > "${WORK_DIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args=" $* "
PODS_JSON='{"items":[{"metadata":{"name":"sample-pod"}}]}'
[ -z "${STUB_PODS_JSON:-}" ] || PODS_JSON="$STUB_PODS_JSON"
case "$args" in
  *" get deploy sample "*) printf '{"app":"sample"}' ;;
  *" get deploy "*) [ -z "${STUB_DEPLOY_LIST_FAILS:-}" ] || exit 1; printf '%s' "${STUB_DEPLOYS-sample}" ;;
  *" get pods -l app=sample "*)
    if [ -n "${STUB_PODS_LIST_FAILS:-}" ]; then
      printf 'Error from server (Forbidden): cannot list pods\nsecond line\n' >&2
      exit 1
    fi
    printf '%s' "$PODS_JSON" ;;
  *" get pod old-pod "*) printf 'app' ;;
  *" get pod sample-pod "*)
    if [ -n "${STUB_POD_READ_FAILS:-}" ]; then
      printf 'Error from server (NotFound): pod gone\n' >&2
      exit 1
    fi
    case "$args" in
      *initContainers*) printf '%s' "${STUB_INIT_CONTAINERS-}" ;;
      *) printf '%s' "${STUB_CONTAINERS-app}" ;;
    esac ;;
esac
exit 0
STUB
  chmod +x "${WORK_DIR}/bin/kubectl"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${WORK_DIR}/bin/sleep"
  chmod +x "${WORK_DIR}/bin/sleep"
}

teardown() {
  rm -rf "${WORK_DIR}"
}

@test "peer-authentication probe fails when the product pod has no istio-proxy" {
  run env STUB_CONTAINERS=app RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: Pod sample-pod missing istio-proxy sidecar"* ]]
  [[ "${output}" != *"Creating non-mesh namespace"* ]]
}

@test "peer-authentication probe fails when no Running product pod exists" {
  run env STUB_PODS_JSON='{"items":[]}' RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Running pods found for deployment/sample"* ]]
}

@test "peer-authentication probe accepts istio-proxy as a regular container" {
  run env STUB_CONTAINERS="app istio-proxy" RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= \
    bash "${PROBE}"
  [[ "${output}" == *"PASS: all deployments rolled out with istio-proxy sidecars"* ]]
}

@test "peer-authentication probe accepts istio-proxy as a native sidecar init container" {
  run env STUB_INIT_CONTAINERS=istio-proxy RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= \
    bash "${PROBE}"
  [[ "${output}" == *"PASS: all deployments rolled out with istio-proxy sidecars"* ]]
}

@test "peer-authentication probe ignores a terminating old pod that has no istio-proxy" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}},'
  pods+='{"metadata":{"name":"sample-pod"}}]}'
  run env STUB_PODS_JSON="${pods}" STUB_CONTAINERS="app istio-proxy" RELEASE=sample \
    NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [[ "${output}" == *"PASS: all deployments rolled out with istio-proxy sidecars"* ]]
  [[ "${output}" != *"old-pod"* ]]
}

@test "peer-authentication probe fails when the Deployment list call fails" {
  run env STUB_DEPLOY_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: cannot list the Deployments in namespace sample"* ]]
  [[ "${output}" != *"PASS: all deployments rolled out"* ]]
}

@test "peer-authentication probe fails when the namespace has no Deployment" {
  run env STUB_DEPLOYS= RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Deployments found in namespace sample"* ]]
  [[ "${output}" != *"PASS: all deployments rolled out"* ]]
}

@test "peer-authentication probe fails when every product pod is terminating" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}}]}'
  run env STUB_PODS_JSON="${pods}" RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Running pods found for deployment/sample"* ]]
  [[ "${output}" != *"PASS: all deployments rolled out"* ]]
}

@test "peer-authentication probe names the cause when the pod list call fails" {
  run env STUB_PODS_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not list the pods of release sample in ns/sample: Error from server (Forbidden): cannot list pods"* ]]
  [[ "${output}" != *"second line"* ]]
  [[ "${output}" != *"PASS: all deployments rolled out"* ]]
}

@test "peer-authentication probe names the cause when a pod read fails" {
  run env STUB_POD_READ_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not read pod sample-pod in ns/sample: Error from server (NotFound): pod gone"* ]]
}
