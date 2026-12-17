#!/usr/bin/env bats

# The mtls-rotation and service-profile probes must fail when no product pod was checked
# for linkerd-proxy. kubectl is stubbed; the cases read the output of the proxy check.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  ASSERT_DIR="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/linkerd-proxy-check-XXXXXX")"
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

probe_run() {
  local probe="$1"
  shift
  run env "$@" RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= timeout 60 bash "${ASSERT_DIR}/${probe}"
}

@test "mtls-rotation and service-profile probes fail when the Deployment list call fails" {
  for probe in linkerd-mtls-rotation.sh linkerd-service-profile.sh; do
    probe_run "${probe}" STUB_DEPLOY_LIST_FAILS=1
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"FAIL: cannot list the Deployments in namespace sample"* ]]
  done
}

@test "mtls-rotation and service-profile probes fail when the namespace has zero Deployments" {
  for probe in linkerd-mtls-rotation.sh linkerd-service-profile.sh; do
    probe_run "${probe}" STUB_DEPLOYS=
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"FAIL: no Deployments found in namespace sample"* ]]
  done
}

@test "mtls-rotation and service-profile probes fail when every product pod is terminating" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}}]}'
  for probe in linkerd-mtls-rotation.sh linkerd-service-profile.sh; do
    probe_run "${probe}" STUB_PODS_JSON="${pods}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"zero pods checked"* ]]
  done
}

@test "mtls-rotation and service-profile probes fail when the Running pod has no linkerd-proxy" {
  for probe in linkerd-mtls-rotation.sh linkerd-service-profile.sh; do
    probe_run "${probe}" STUB_CONTAINERS=app
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"FAIL: Pod sample-pod missing linkerd-proxy sidecar"* ]]
  done
}

@test "mtls-rotation and service-profile probes accept a native sidecar and skip a terminating pod" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}},'
  pods+='{"metadata":{"name":"sample-pod"}}]}'
  for probe in linkerd-mtls-rotation.sh linkerd-service-profile.sh; do
    probe_run "${probe}" STUB_PODS_JSON="${pods}" STUB_CONTAINERS=app \
      STUB_INIT_CONTAINERS=linkerd-proxy
    [[ "${output}" == *"✓ Pod sample-pod: linkerd-proxy sidecar present"* ]]
    [[ "${output}" != *"Pod old-pod"* ]]
  done
}

@test "mtls-rotation and service-profile probes name the cause when the pod list call fails" {
  for probe in linkerd-mtls-rotation.sh linkerd-service-profile.sh; do
    probe_run "${probe}" STUB_PODS_LIST_FAILS=1
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"FAIL: could not list the pods of release sample in ns/sample: stub: forbidden to list pods"* ]]
    [[ "${output}" != *"second line"* ]]
  done
}
