#!/usr/bin/env bats

# The sidecar-injection probe must end in FAIL when no product pod was checked, and must find
# istio-proxy in spec.containers or spec.initContainers. kubectl is stubbed.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/istio-sidecar-injection.sh"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/istio-sidecar-inj-XXXXXX")"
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
  *" get pod sample-pod "*)
    if [ -n "${STUB_POD_READ_FAILS:-}" ]; then
      printf 'Error from server (NotFound): pod gone\n' >&2
      exit 1
    fi
    case "$args" in
      *initContainers*) printf '%s' "${STUB_INIT_CONTAINERS-}" ;;
      *) printf '%s' "${STUB_CONTAINERS-app}" ;;
    esac ;;
  *" get pod ct-mesh-probe "*) printf 'curl' ;;
  *" exec ct-mesh-probe "*) printf '200' ;;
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

@test "sidecar-injection probe fails when the Deployment list call fails" {
  run env STUB_DEPLOY_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: cannot list the Deployments in namespace sample"* ]]
  [[ "${output}" != *"PASS: every Running product pod"* ]]
}

@test "sidecar-injection probe fails when the namespace has no Deployment" {
  run env STUB_DEPLOYS= RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Deployments found in namespace sample"* ]]
  [[ "${output}" != *"PASS: every Running product pod"* ]]
}

@test "sidecar-injection probe fails when every product pod is terminating" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}}]}'
  run env STUB_PODS_JSON="${pods}" RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Running pods found for deployment/sample"* ]]
  [[ "${output}" != *"PASS: every Running product pod"* ]]
}

@test "sidecar-injection probe passes when istio-proxy is only a native sidecar init container" {
  run env STUB_CONTAINERS=app STUB_INIT_CONTAINERS=istio-proxy RELEASE=sample NAMESPACE=sample \
    KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: every Running product pod has exactly 2 containers including istio-proxy"* ]]
  [[ "${output}" == *"PASS: istio sidecar injection integration verified"* ]]
}

@test "sidecar-injection probe fails when a Running pod has no istio-proxy" {
  run env STUB_CONTAINERS="app helper" RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: Pod sample-pod missing istio-proxy sidecar"* ]]
}

@test "sidecar-injection probe ignores a terminating old pod that has no istio-proxy" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}},'
  pods+='{"metadata":{"name":"sample-pod"}}]}'
  run env STUB_PODS_JSON="${pods}" STUB_CONTAINERS="app istio-proxy" RELEASE=sample \
    NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"old-pod"* ]]
}

@test "sidecar-injection probe names the cause when the pod list call fails" {
  run env STUB_PODS_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not list the pods of release sample in ns/sample: Error from server (Forbidden): cannot list pods"* ]]
  [[ "${output}" != *"second line"* ]]
  [[ "${output}" != *"PASS: every Running product pod"* ]]
}

@test "sidecar-injection probe names the cause when a pod read fails" {
  run env STUB_POD_READ_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not read pod sample-pod in ns/sample: Error from server (NotFound): pod gone"* ]]
}
