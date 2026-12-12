#!/usr/bin/env bats
# Hermetic tests for examples/sample-product-chart/chart-test/assertions/thanos-live.sh.
# kubectl is stubbed and serves fixture JSON; curl is stubbed to fail so any
# direct HTTP call (outside the API server proxy) breaks the test.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/thanos-live.sh"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  FIX_DIR="${WORK_DIR}/fixtures"
  STUB_LOG="${WORK_DIR}/kubectl.log"
  mkdir -p "${STUB_DIR}" "${FIX_DIR}" "${WORK_DIR}/artifacts"
  : > "${STUB_LOG}"

  export STUB_LOG
  export SM_FIXTURE="${FIX_DIR}/servicemonitors.json"
  export STORES_FIXTURE="${FIX_DIR}/stores.json"
  export QUERY_FIXTURE="${FIX_DIR}/query.json"
  export PATH="${STUB_DIR}:${PATH}"
  export ARTIFACTS_DIR="${WORK_DIR}/artifacts"
  export REPORT_DIR="${WORK_DIR}"
  export RELEASE=sample NAMESPACE=sample
  export THANOS_PROBE_ATTEMPTS=2 THANOS_PROBE_INTERVAL=0
  unset KUBE_CONTEXT

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "${STUB_LOG}"
raw=""
prev=""
for arg in "$@"; do
  [ "${prev}" = "--raw" ] && raw="${arg}"
  prev="${arg}"
done
if [ -n "${raw}" ]; then
  case "${raw}" in
    */api/v1/stores) cat "${STORES_FIXTURE}" ;;
    */api/v1/query\?*) cat "${QUERY_FIXTURE}" ;;
    *) exit 1 ;;
  esac
  exit 0
fi
if [[ " $* " == *" servicemonitors.monitoring.coreos.com "* ]]; then
  cat "${SM_FIXTURE}"
  exit 0
fi
exit 1
STUB

  cat > "${STUB_DIR}/curl" <<'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "${STUB_LOG}"
exit 1
STUB
  chmod +x "${STUB_DIR}/kubectl" "${STUB_DIR}/curl"

  write_good_fixtures
}

teardown() {
  rm -rf "${WORK_DIR}"
}

write_good_fixtures() {
  cat > "${SM_FIXTURE}" <<'JSON'
{"items":[{"metadata":{"name":"sample-orders-api","namespace":"sample","labels":{"app.kubernetes.io/instance":"sample","release":"kps"}}}]}
JSON
  cat > "${STORES_FIXTURE}" <<'JSON'
{"status":"success","data":{"sidecar":[{"name":"10.244.0.12:10901","lastCheck":"2026-12-10T00:00:00Z","lastError":null,"labelSets":[{"cluster":"helm-testgrid-matrix","prometheus":"monitoring/kps-prometheus","prometheus_replica":"prometheus-kps-prometheus-0"}]}]}}
JSON
  write_query '{"__name__":"version","cluster":"helm-testgrid-matrix","namespace":"sample","product_example_com_team":"payments","product_example_com_tier":"backend","service":"sample-orders-api","version":"v0.6.0"}'
}

write_query() {
  printf '{"status":"success","data":{"resultType":"vector","result":[{"metric":%s,"value":[1765324800,"1"]}]}}\n' "$1" > "${QUERY_FIXTURE}"
}

@test "thanos probe: PASS on correct evidence and saves artifacts" {
  run bash "${PROBE}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS: Thanos Query returns product series"* ]]
  [ -s "${ARTIFACTS_DIR}/thanos/servicemonitors.json" ]
  [ -s "${ARTIFACTS_DIR}/thanos/stores.json" ]
  [ -s "${ARTIFACTS_DIR}/thanos/query.json" ]
}

@test "thanos probe: queries through the API server proxy with dedup, never curl" {
  run bash "${PROBE}"
  [ "$status" -eq 0 ]
  proxy_calls=$(grep -c -- '--raw /api/v1/namespaces/thanos/services/http:thanos-query:http/proxy/api/v1/' "${STUB_LOG}")
  [ "${proxy_calls}" -ge 2 ]
  dedup_calls=$(grep -c 'query?query=version%7Bnamespace%3D%22sample%22%7D&dedup=true' "${STUB_LOG}")
  [ "${dedup_calls}" -eq 1 ]
  curl_calls=$(grep -c '^curl ' "${STUB_LOG}" || true)
  [ "${curl_calls}" -eq 0 ]
}

@test "thanos probe: passes --context when KUBE_CONTEXT is set" {
  KUBE_CONTEXT=kind-helm-testgrid-matrix-thanos-x run bash "${PROBE}"
  [ "$status" -eq 0 ]
  ctx_calls=$(grep -c -- '--context kind-helm-testgrid-matrix-thanos-x' "${STUB_LOG}")
  total_calls=$(grep -c '^kubectl ' "${STUB_LOG}")
  [ "${ctx_calls}" -eq "${total_calls}" ]
}

@test "thanos probe: FAIL without ARTIFACTS_DIR" {
  ARTIFACTS_DIR="${WORK_DIR}/missing" run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: ARTIFACTS_DIR"* ]]
}

@test "thanos probe: FAIL when no ServiceMonitor exists" {
  printf '%s\n' '{"items":[]}' > "${SM_FIXTURE}"
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: no ServiceMonitor"* ]]
}

@test "thanos probe: FAIL when the ServiceMonitor lacks release=kps" {
  printf '%s\n' '{"items":[{"metadata":{"labels":{"app.kubernetes.io/instance":"sample","release":"other"}}}]}' > "${SM_FIXTURE}"
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: no ServiceMonitor"* ]]
}

@test "thanos probe: FAIL when Thanos Query lists no sidecar" {
  printf '%s\n' '{"status":"success","data":{}}' > "${STORES_FIXTURE}"
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query lists no healthy sidecar"* ]]
}

@test "thanos probe: FAIL when the only sidecar has a lastError" {
  printf '%s\n' '{"status":"success","data":{"sidecar":[{"name":"10.244.0.12:10901","lastError":"connection refused"}]}}' > "${STORES_FIXTURE}"
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query lists no healthy sidecar"* ]]
}

@test "thanos probe: FAIL when the stores endpoint is unreachable" {
  rm -f "${STORES_FIXTURE}"
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query lists no healthy sidecar"* ]]
}

@test "thanos probe: FAIL when the query returns no series" {
  printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}' > "${QUERY_FIXTURE}"
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query returned no"* ]]
}

@test "thanos probe: FAIL when the query status is error" {
  printf '%s\n' '{"status":"error","errorType":"bad_data","error":"parse error"}' > "${QUERY_FIXTURE}"
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query returned no"* ]]
}

@test "thanos probe: FAIL on a wrong product team label" {
  write_query '{"__name__":"version","cluster":"helm-testgrid-matrix","namespace":"sample","product_example_com_team":"billing","product_example_com_tier":"backend"}'
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query returned no"* ]]
}

@test "thanos probe: FAIL when the product tier label is missing" {
  write_query '{"__name__":"version","cluster":"helm-testgrid-matrix","namespace":"sample","product_example_com_team":"payments"}'
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query returned no"* ]]
}

@test "thanos probe: FAIL when the Prometheus external label is missing" {
  write_query '{"__name__":"version","namespace":"sample","product_example_com_team":"payments","product_example_com_tier":"backend"}'
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query returned no"* ]]
}

@test "thanos probe: FAIL when dedup left prometheus_replica on the series" {
  write_query '{"__name__":"version","cluster":"helm-testgrid-matrix","namespace":"sample","product_example_com_team":"payments","product_example_com_tier":"backend","prometheus_replica":"prometheus-kps-prometheus-0"}'
  run bash "${PROBE}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: Thanos Query returned no"* ]]
}
