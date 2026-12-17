#!/usr/bin/env bats

# The basic-mesh probe must fail when no product pod was checked for linkerd-proxy.
# kubectl is stubbed. Only the proxy check is under test; the later steps of the probe
# run against the stub, so the cases read the output, not the exit status, for a pass.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/linkerd-basic-mesh.sh"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/linkerd-basic-mesh-XXXXXX")"
  mkdir -p "${WORK_DIR}/bin"
  export PATH="${WORK_DIR}/bin:${PATH}"

  cat > "${WORK_DIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args=" $* "
PODS_JSON='{"items":[{"metadata":{"name":"sample-pod"}}]}'
[ -z "${STUB_PODS_JSON:-}" ] || PODS_JSON="$STUB_PODS_JSON"
case "$args" in
  *" get deploy sample "*) printf '{"app":"sample"}' ;;
  *" get deploy "*)
    [ -z "${STUB_DEPLOY_LIST_FAILS:-}" ] || { echo "stub: list failed" >&2; exit 1; }
    printf '%s' "${STUB_DEPLOYS-sample}" ;;
  *" get pods -l app=sample "*)
    [ -z "${STUB_PODS_LIST_FAILS:-}" ] || {
      printf 'stub: forbidden to list pods\nsecond line\n' >&2
      exit 1
    }
    # -o json lists the pods as JSON; a jsonpath call lists the names only (old probe form).
    case "$args" in
      *" -o json "*) printf '%s' "$PODS_JSON" ;;
      *) printf '%s' "$PODS_JSON" | jq -r '.items[].metadata.name' | tr '\n' ' ' ;;
    esac ;;
  *" get pod old-pod "*) printf 'app' ;;
  *" get pod sample-pod "*"initContainers"*) printf '%s' "${STUB_INIT_CONTAINERS-}" ;;
  *" get pod sample-pod "*) printf '%s' "${STUB_CONTAINERS-app}" ;;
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

@test "basic-mesh probe fails when the Deployment list call fails" {
  run env STUB_DEPLOY_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: cannot list the Deployments in namespace sample"* ]]
  [[ "${output}" != *"PASS: all deployments rolled out"* ]]
}

@test "basic-mesh probe fails when the namespace has zero Deployments" {
  run env STUB_DEPLOYS= RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Deployments found in namespace sample"* ]]
  [[ "${output}" != *"PASS: all deployments rolled out"* ]]
}

@test "basic-mesh probe fails when every product pod is terminating (zero pods checked)" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}}]}'
  run env STUB_PODS_JSON="${pods}" RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"zero pods checked"* ]]
  [[ "${output}" != *"PASS: every Running product pod"* ]]
}

@test "basic-mesh probe fails when the Running pod has no linkerd-proxy" {
  run env STUB_CONTAINERS=app RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: Pod sample-pod missing linkerd-proxy sidecar"* ]]
}

@test "basic-mesh probe ignores a terminating old pod that has no linkerd-proxy" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}},'
  pods+='{"metadata":{"name":"sample-pod"}}]}'
  run env STUB_PODS_JSON="${pods}" STUB_CONTAINERS="app linkerd-proxy" RELEASE=sample \
    NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [[ "${output}" == *"PASS: every Running product pod has exactly 2 containers"* ]]
  [[ "${output}" != *"old-pod"* ]]
}

@test "basic-mesh probe accepts linkerd-proxy as a native sidecar init container" {
  run env STUB_CONTAINERS=app STUB_INIT_CONTAINERS=linkerd-proxy RELEASE=sample \
    NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [[ "${output}" == *"PASS: every Running product pod has exactly 2 containers"* ]]
}

@test "basic-mesh probe names the cause when the pod list call fails" {
  run env STUB_PODS_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not list the pods of release sample in ns/sample: stub: forbidden to list pods"* ]]
  [[ "${output}" != *"second line"* ]]
}
