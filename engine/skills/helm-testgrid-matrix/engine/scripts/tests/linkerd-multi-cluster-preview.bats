#!/usr/bin/env bats

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/linkerd-multi-cluster-preview.sh"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/linkerd-mc-preview-XXXXXX")"
  mkdir -p "${WORK_DIR}/bin"
  export PATH="${WORK_DIR}/bin:${PATH}"

  cat > "${WORK_DIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args=" $* "
PODS_JSON='{"items":[{"metadata":{"name":"sample-pod"}}]}'
[ -z "${STUB_PODS_JSON:-}" ] || PODS_JSON="$STUB_PODS_JSON"
GW_READY_JSON='{"items":[{"metadata":{"name":"gw-pod"},"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}'
case "$args" in
  *" get deploy sample -o jsonpath"*) printf '{"app":"sample"}' ;;
  *" get deploy -o jsonpath"*)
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
  *" get pod sample-pod "*"initContainers"*) printf '%s' "${STUB_INIT_CONTAINERS-}" ;;
  *" get pod sample-pod "*) printf '%s' "${STUB_CONTAINERS-app}" ;;
  *" get pod old-pod "*) printf 'app' ;;
  *" get deploy linkerd-gateway -o jsonpath"*) printf '{"app":"linkerd-gateway"}' ;;
  *" get deploy linkerd-gateway "*) [ -z "${STUB_NO_GATEWAY:-}" ] || exit 1 ;;
  *" get pods -l app=linkerd-gateway "*)
    printf '%s' "${STUB_GW_PODS:-$GW_READY_JSON}" ;;
  *" apply -f - "*)
    cat >/dev/null
    [ -z "${STUB_APPLY_FAILS:-}" ] || { echo 'stub: spec.probeSpec.port must be of type string' >&2; exit 1; } ;;
  *" get link target-cluster "*)
    [ -z "${STUB_LINK_GET_FAILS:-}" ] || { echo 'stub: links "target-cluster" not found' >&2; exit 1; } ;;
  *" get link -o name"*) printf 'link.multicluster.linkerd.io/target-cluster' ;;
esac
exit 0
STUB
  chmod +x "${WORK_DIR}/bin/kubectl"
}

teardown() {
  rm -rf "${WORK_DIR}"
}

@test "preview probe passes when the product pod has the linkerd-proxy container" {
  run env STUB_CONTAINERS='app linkerd-proxy' RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= \
    bash "${PROBE}"
  [ "${status}" -eq 0 ] || {
    printf '%s\n' "${output}" >&2
    false
  }
}

@test "preview probe fails when the product pod has no linkerd-proxy container" {
  run env STUB_CONTAINERS='app' RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"missing linkerd-proxy sidecar"* ]]
}

@test "preview probe fails when the Deployment list call fails" {
  run env STUB_DEPLOY_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: cannot list the Deployments in namespace sample"* ]]
}

@test "preview probe fails when the namespace has zero Deployments" {
  run env STUB_DEPLOYS= RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Deployments found in namespace sample"* ]]
  [[ "${output}" != *"PASS: linkerd multi-cluster preview"* ]]
}

@test "preview probe fails when every product pod is terminating (zero pods checked)" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}}]}'
  run env STUB_PODS_JSON="${pods}" RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"zero pods checked"* ]]
}

@test "preview probe ignores a terminating old pod that has no linkerd-proxy" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}},'
  pods+='{"metadata":{"name":"sample-pod"}}]}'
  run env STUB_PODS_JSON="${pods}" STUB_CONTAINERS='app linkerd-proxy' RELEASE=sample \
    NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"old-pod"* ]]
}

@test "preview probe accepts linkerd-proxy as a native sidecar init container" {
  run env STUB_CONTAINERS=app STUB_INIT_CONTAINERS=linkerd-proxy RELEASE=sample \
    NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 0 ]
}

@test "preview probe names the cause when the pod list call fails" {
  run env STUB_PODS_LIST_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not list the pods of release sample in ns/sample: stub: forbidden to list pods"* ]]
  [[ "${output}" != *"second line"* ]]
}

@test "preview probe fails when the gateway deployment has no Ready pod" {
  run env STUB_GW_PODS='{"items":[{"metadata":{"name":"gw-pod"},"status":{"conditions":[{"type":"Ready","status":"False"}]}}]}' \
    STUB_CONTAINERS='app linkerd-proxy' RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no Ready gateway pod for selector app=linkerd-gateway (Ready pods: 0)"* ]]
}

@test "preview probe passes with one Ready gateway pod selected by the deployment selector" {
  run env STUB_CONTAINERS='app linkerd-proxy' RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= \
    bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✓ gateway pods Ready: 1 (selector app=linkerd-gateway)"* ]]
}

@test "preview probe skips the gateway check when only linkerd-service-mirror exists" {
  run env STUB_NO_GATEWAY=1 STUB_CONTAINERS='app linkerd-proxy' RELEASE=sample NAMESPACE=sample \
    KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"The chart has no linkerd-gateway"* ]]
  [[ "${output}" != *"WARN"* ]]
}

@test "preview probe fails with the apply error when the Link cannot be applied" {
  run env STUB_APPLY_FAILS=1 STUB_CONTAINERS='app linkerd-proxy' RELEASE=sample NAMESPACE=sample \
    KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not apply the preview Link: stub: spec.probeSpec.port must be of type string"* ]]
  [[ "${output}" != *"Link resource authored"* ]]
}

@test "preview probe fails when the Link is missing after the apply" {
  run env STUB_LINK_GET_FAILS=1 STUB_CONTAINERS='app linkerd-proxy' RELEASE=sample NAMESPACE=sample \
    KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: Link 'target-cluster' not found after apply"* ]]
  [[ "${output}" != *"Link resource authored"* ]]
}
