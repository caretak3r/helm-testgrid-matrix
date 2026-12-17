#!/usr/bin/env bats

# The multi-host probe must route each host by its own VirtualService rule and must prove that
# each host is answered by its own backend (a marker in the body), not only by HTTP 200.
# kubectl is stubbed: a `run` call answers with the body of the Host header that it carries.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/istio-ingress-gateway-multi-host.sh"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/istio-multi-host-XXXXXX")"
  mkdir -p "${WORK_DIR}/bin"
  export PATH="${WORK_DIR}/bin:${PATH}"
  export APPLIED="${WORK_DIR}/applied.yaml"

  cat > "${WORK_DIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args=" $* "
case "$args" in
  *" apply "*) cat > "${APPLIED}"; printf '%s' "${STUB_APPLY_OUT-}" ;;
  *" get gateway "*) printf 'sample-igw-multi' ;;
  *" get pod "*) printf '10.0.0.9' ;;
  *" exec "*) [ -z "${STUB_EXEC_FAILS:-}" ] || exit 1 ;;
  *"Host: skywatcher."*) printf '%s\nHTTP_CODE=200\n' "${STUB_SW_BODY-backend=skywatcher}" ;;
  *"Host: api."*) printf '%s\nHTTP_CODE=200\n' "${STUB_API_BODY-backend=scope}" ;;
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

@test "multi-host probe passes when each host answers from its own backend" {
  run env RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: multi-host routing"* ]]
}

@test "multi-host probe fails when both hosts answer from the skywatcher backend" {
  run env STUB_API_BODY=backend=skywatcher RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: api host did not reach its own backend"* ]]
  [[ "${output}" != *"PASS: multi-host routing"* ]]
}

@test "multi-host probe fails when both hosts answer from the scope backend" {
  run env STUB_SW_BODY=backend=scope RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: skywatcher host did not reach its own backend"* ]]
}

@test "multi-host probe fails when the marker page cannot be written" {
  run env STUB_EXEC_FAILS=1 RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: cannot write the marker page"* ]]
}

@test "multi-host probe fails when Istio reports an unused VirtualService rule" {
  run env STUB_APPLY_OUT='Warning: virtualService rule #1 not used (all matches used by prior rules)' \
    RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: Istio reports a VirtualService rule"* ]]
}

@test "multi-host VirtualService has no catch-all match and sends each host to its own Service" {
  run env RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"
  [ "${status}" -eq 0 ]
  ! grep -qE 'prefix: /' "${APPLIED}"
  grep -qF 'exact: "skywatcher.sample.test.local"' "${APPLIED}"
  grep -qF 'exact: "api.sample.test.local"' "${APPLIED}"
  grep -qF 'host: "sample-scope.sample.svc.cluster.local"' "${APPLIED}"
}
