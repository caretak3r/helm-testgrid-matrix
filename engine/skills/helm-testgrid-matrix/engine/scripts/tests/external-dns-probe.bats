#!/usr/bin/env bats
# Hermetic tests for the external-dns live probe. kubectl is stubbed; the
# stub serves the Service JSON and dig answers from files in WORK_DIR.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/external-dns-live.sh"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  STUB_LOG="${WORK_DIR}/commands.log"
  mkdir -p "${STUB_DIR}" "${WORK_DIR}/artifacts"
  : > "${STUB_LOG}"

  export STUB_LOG WORK_DIR
  export PATH="${STUB_DIR}:${PATH}"
  export RELEASE=sample NAMESPACE=sample KUBE_CONTEXT=kind-helm-testgrid-matrix-network-test
  export ARTIFACTS_DIR="${WORK_DIR}/artifacts"
  export EXTERNAL_DNS_PROBE_TIMEOUT=0 EXTERNAL_DNS_PROBE_INTERVAL=0

  write_service "web.htm.test" "10.96.12.34"
  printf '10.96.12.34\n' > "${WORK_DIR}/dig-a"
  printf '"heritage=external-dns,external-dns/owner=htm-network,external-dns/resource=service/sample/sample"\n' \
    > "${WORK_DIR}/dig-txt-prefixed"
  : > "${WORK_DIR}/dig-txt-plain"
  printf 'level=info msg="Adding RR: web.htm.test 60 A 10.96.12.34"\nlevel=info msg="config: RFC2136TSIGSecret=fixture-secret-value"\n' \
    > "${WORK_DIR}/edns-logs"

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "${STUB_LOG}"
args=" $* "
case "${args}" in
  *" get svc "*) cat "${WORK_DIR}/service.json" ;;
  *" logs "*) cat "${WORK_DIR}/edns-logs" ;;
  *" wait "*) exit "${STUB_WAIT_RC:-0}" ;;
  *" run "*|*" delete "*) exit 0 ;;
  *" exec "*" dig "*)
    record="${*: -1}"
    name="${*: -2:1}"
    if [ "${record}" = "A" ]; then
      cat "${WORK_DIR}/dig-a"
    elif [[ "${name}" == a-* ]]; then
      cat "${WORK_DIR}/dig-txt-prefixed"
    else
      cat "${WORK_DIR}/dig-txt-plain"
    fi
    ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 99 ;;
esac
STUB
  chmod +x "${STUB_DIR}/kubectl"
}

teardown() {
  rm -rf "${WORK_DIR}"
}

write_service() {
  local host="$1" ip="$2" ann=""
  [ -n "${host}" ] && ann=$(printf '"external-dns.alpha.kubernetes.io/hostname":"%s",' "${host}")
  printf '{"items":[{"metadata":{"name":"sample","annotations":{%s"external-dns.alpha.kubernetes.io/ttl":"60"}},"spec":{"clusterIP":"%s"}}]}\n' \
    "${ann}" "${ip}" > "${WORK_DIR}/service.json"
}

probe_pod_runs() { grep -c ' run edns-probe-' "${STUB_LOG}" || true; }

assert_probe_pod_deleted() {
  local pod
  pod=$(grep -o ' run edns-probe-[0-9a-f]*' "${STUB_LOG}" | awk '{print $2}')
  [ -n "${pod}" ]
  [ "$(grep -c " delete pod ${pod} " "${STUB_LOG}")" -eq 1 ]
}

@test "probe passes when the published A record equals the Service ClusterIP and TXT ownership matches" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: A web.htm.test @bind.dns-fixture.svc.cluster.local = 10.96.12.34"* ]]
  [[ "${output}" == *"PASS: TXT a-web.htm.test owned by htm-network for service/sample/sample"* ]]
  [ "$(grep -c '^a_answer: 10.96.12.34$' "${ARTIFACTS_DIR}/external-dns/summary.txt")" -eq 1 ]
  [ "$(grep -c '^10.96.12.34$' "${ARTIFACTS_DIR}/external-dns/dig-a.txt")" -eq 1 ]
  [ "$(probe_pod_runs)" -eq 1 ]
  assert_probe_pod_deleted
  [ "$(grep -c -- '--context kind-helm-testgrid-matrix-network-test' "${STUB_LOG}")" -eq "$(wc -l < "${STUB_LOG}")" ]
}

@test "probe accepts a TXT ownership record on the bare hostname" {
  cp "${WORK_DIR}/dig-txt-prefixed" "${WORK_DIR}/dig-txt-plain"
  : > "${WORK_DIR}/dig-txt-prefixed"
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: TXT web.htm.test owned by htm-network"* ]]
}

@test "probe fails when the Service has no hostname annotation" {
  write_service "" "10.96.12.34"
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: Service sample/sample has no external-dns.alpha.kubernetes.io/hostname annotation"* ]]
  [ "$(probe_pod_runs)" -eq 0 ]
}

@test "probe fails when the release has no Service" {
  printf '{"items":[]}\n' > "${WORK_DIR}/service.json"
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: expected exactly 1 product Service for release sample, found 0"* ]]
}

@test "probe fails when DNS returns a different address" {
  printf '10.96.99.99\n' > "${WORK_DIR}/dig-a"
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: A web.htm.test @bind.dns-fixture.svc.cluster.local = '10.96.99.99', want exactly '10.96.12.34'"* ]]
  assert_probe_pod_deleted
}

@test "probe fails when DNS returns the right address plus an extra one" {
  printf '10.96.12.34\n10.96.99.99\n' > "${WORK_DIR}/dig-a"
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"want exactly '10.96.12.34'"* ]]
}

@test "probe fails within the bounded wait when DNS has no answer" {
  : > "${WORK_DIR}/dig-a"
  export EXTERNAL_DNS_PROBE_TIMEOUT=1
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"= '', want exactly '10.96.12.34' after 1s"* ]]
  [ "$(grep -c ' exec edns-probe-.* web.htm.test A' "${STUB_LOG}")" -ge 1 ]
  assert_probe_pod_deleted
}

@test "probe fails when the TXT ownership record is missing" {
  : > "${WORK_DIR}/dig-txt-prefixed"
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no TXT ownership record (owner=htm-network, resource=service/sample/sample)"* ]]
  assert_probe_pod_deleted
}

@test "probe fails when the TXT record belongs to another owner" {
  printf '"heritage=external-dns,external-dns/owner=someone-else,external-dns/resource=service/sample/sample"\n' \
    > "${WORK_DIR}/dig-txt-prefixed"
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: no TXT ownership record"* ]]
}

@test "probe fails when external-dns is not Available" {
  export STUB_WAIT_RC=1
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL: external-dns Deployment not Available in external-dns"* ]]
  [ "$(probe_pod_runs)" -eq 0 ]
}

@test "failure evidence keeps record lines and drops secret-bearing log lines" {
  printf '10.96.99.99\n' > "${WORK_DIR}/dig-a"
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  [ "$(grep -c 'Adding RR: web.htm.test' "${ARTIFACTS_DIR}/external-dns/external-dns-log-excerpt.txt")" -eq 1 ]
  [ "$(grep -rc 'fixture-secret-value' "${ARTIFACTS_DIR}" | awk -F: '{s+=$2} END {print s+0}')" -eq 0 ]
  [ "$(grep -c 'fixture-secret-value' <<<"${output}" || true)" -eq 0 ]
}
