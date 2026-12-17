#!/usr/bin/env bats

# The proxy check of linkerd-live.sh. openssl, helm, kubectl and sleep are stubbed. The cases read
# the output of the proxy check; the later steps of the probe run against the stubs.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/linkerd-live.sh"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/linkerd-live-XXXXXX")"
  mkdir -p "${WORK_DIR}/bin" "${WORK_DIR}/artifacts/manifests"
  export PATH="${WORK_DIR}/bin:${PATH}"

  cat > "${WORK_DIR}/bin/openssl" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "rand" ]; then
  printf '%016x\n' "$$"
  exit 0
fi
out=""
while [ "$#" -gt 0 ]; do
  [ "$1" != "-out" ] || out="${2:-}"
  shift
done
[ -z "${out}" ] || printf '%s\n' fixture > "${out}"
exit 0
STUB

  cat > "${WORK_DIR}/bin/helm" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" list "*) printf '%s\n' '[{"name":"linkerd-control-plane","chart":"linkerd-control-plane-1.16.11"}]' ;;
esac
exit 0
STUB

  cat > "${WORK_DIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args=" $* "
PODS_JSON='{"items":[{"metadata":{"name":"sample-pod"}}]}'
[ -z "${STUB_PODS_JSON:-}" ] || PODS_JSON="$STUB_PODS_JSON"
case "$args" in
  *" get deploy -l app.kubernetes.io/instance=sample "*) printf 'sample\n' ;;
  *" get deploy sample "*) printf '{"app":"sample"}' ;;
  *" -n linkerd get pods "*status.conditions*) printf 'True' ;;
  *" -n linkerd get pods "*) printf '{"items":[]}' ;;
  *" get mutatingwebhookconfiguration "*) printf 'linkerd-proxy-injector-webhook-config\n' ;;
  *" get ns sample -o yaml "*) printf 'kind: Namespace\n' ;;
  *" get ns sample "*) printf 'enabled' ;;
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

  printf '#!/usr/bin/env bash\nexit 0\n' > "${WORK_DIR}/bin/sleep"
  chmod +x "${WORK_DIR}/bin/openssl" "${WORK_DIR}/bin/helm" "${WORK_DIR}/bin/kubectl" \
    "${WORK_DIR}/bin/sleep"
}

teardown() {
  rm -rf "${WORK_DIR}"
}

probe_run() {
  run env "$@" ARTIFACTS_DIR="${WORK_DIR}/artifacts" RELEASE=sample NAMESPACE=sample \
    KUBE_CONTEXT= timeout 120 bash "${PROBE}"
}

@test "live probe passes the proxy check when linkerd-proxy is a native sidecar init container" {
  probe_run STUB_CONTAINERS=app STUB_INIT_CONTAINERS=linkerd-proxy
  [[ "${output}" == *"✓ linkerd-proxy sidecar present"* ]]
  [[ "${output}" == *"PASS: every Running pod for release sample has linkerd-proxy sidecar"* ]]
}

@test "live probe skips a terminating pod that has no linkerd-proxy" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}},'
  pods+='{"metadata":{"name":"sample-pod"}}]}'
  probe_run STUB_PODS_JSON="${pods}" STUB_CONTAINERS="app linkerd-proxy"
  [[ "${output}" == *"PASS: every Running pod for release sample has linkerd-proxy sidecar"* ]]
  [[ "${output}" != *"old-pod"* ]]
}

@test "live probe fails when the Running pod has no linkerd-proxy" {
  probe_run STUB_CONTAINERS=app
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: Pod sample-pod missing linkerd-proxy sidecar"* ]]
  [[ "${output}" != *"PASS: every Running pod"* ]]
}

@test "live probe fails when every product pod is terminating (zero pods checked)" {
  local pods='{"items":[{"metadata":{"name":"old-pod","deletionTimestamp":"2026-01-01T00:00:00Z"}}]}'
  probe_run STUB_PODS_JSON="${pods}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"zero pods checked"* ]]
}

@test "live probe names the cause when the pod list call fails" {
  probe_run STUB_PODS_LIST_FAILS=1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: could not list the pods of release sample in ns/sample: stub: forbidden to list pods"* ]]
  [[ "${output}" != *"second line"* ]]
}
