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
case "$args" in
  *" get deploy sample -o jsonpath"*) printf '{"app":"sample"}' ;;
  *" get deploy -o jsonpath"*) printf 'sample' ;;
  *" get pods -l app=sample "*) printf 'sample-pod' ;;
  *" get pod sample-pod "*) printf '%s' "${STUB_CONTAINERS}" ;;
  *" get pods -l linkerd.io/control-plane-component=gateway "*) printf 'gw-pod' ;;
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
