#!/usr/bin/env bats

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/istio-sidecar-live.sh"
  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/istio-sidecar-live-XXXXXX")"
  mkdir -p "${WORK_DIR}/bin"
  export STUB_LOG="${WORK_DIR}/kubectl.log"
  : > "${STUB_LOG}"
  export PATH="${WORK_DIR}/bin:${PATH}"

  cat > "${WORK_DIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
args=" $* "
printf '%s\n' "$*" >> "$STUB_LOG"
case "$args" in
  *" -l app=istiod "*) printf 'True' ;;
  *" mutatingwebhookconfiguration "*) echo mutatingwebhookconfiguration.admissionregistration.k8s.io/istio-sidecar-injector ;;
  *" get ns "*) printf 'enabled' ;;
  *" get deploy sample "*) printf '{"app":"sample"}' ;;
  *" get deploy "*) printf 'sample' ;;
  *" -l app=sample "*) printf 'sample-pod' ;;
  *" get pod sample-pod "*"initContainers"*) printf 'istio-proxy' ;;
  *" get pod sample-pod "*) printf 'app' ;;
  *" get pod ct-sidecar-live-probe "*) printf 'curl istio-proxy' ;;
  *" get pods -l app.kubernetes.io/instance=sample "*"-o yaml "*) printf 'items:\n- metadata:\n    name: sample-pod\n' ;;
  *" get pods -l app.kubernetes.io/instance=sample "*) printf 'sample-pod' ;;
  *" exec ct-sidecar-live-probe "*) printf '200' ;;
  *" exec sample-pod "*) printf 'connection_security_policy.mutual_tls: 5\n' ;;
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

@test "sidecar live probe captures pods under the run-scoped artifacts dir, not the stale top-level report" {
  local project stale run_artifacts
  project="${WORK_DIR}/project"
  stale="${project}/chart-test/reports/scenario-service-mesh-istio-sidecar-live-20260602-000000/artifacts/manifests"
  run_artifacts="${project}/chart-test/reports/run-1/scenario-service-mesh-istio-sidecar-live-20260716-000000/artifacts"
  mkdir -p "${stale}" "${run_artifacts}/manifests"
  printf '%s\n' stale > "${stale}/pods.yaml"

  run env PROJECT_DIR="${project}" ARTIFACTS_DIR="${run_artifacts}" \
    RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"

  [ "${status}" -eq 0 ] || {
    printf '%s\n' "${output}" >&2
    false
  }
  grep -Fq 'name: sample-pod' "${run_artifacts}/manifests/pods.yaml"
  [ "$(cat "${stale}/pods.yaml")" = stale ]
}

@test "sidecar live probe fails before touching the cluster when ARTIFACTS_DIR is missing" {
  local project
  project="${WORK_DIR}/project"
  mkdir -p "${project}/chart-test/reports/scenario-service-mesh-istio-sidecar-live-old/artifacts/manifests"

  run env -u ARTIFACTS_DIR PROJECT_DIR="${project}" \
    RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${PROBE}"

  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ARTIFACTS_DIR must point to the current scenario's existing artifacts directory"* ]]
  [ ! -s "${STUB_LOG}" ]
  [ ! -e "${project}/chart-test/reports/scenario-service-mesh-istio-sidecar-live-old/artifacts/manifests/pods.yaml" ]
}
