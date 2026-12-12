#!/usr/bin/env bats
# Hermetic tests for examples/sample-product-chart/chart-test/assertions/grafana-live.sh.
# kubectl and curl are stubbed; each test breaks one piece of evidence and
# proves the probe FAILs, and one test proves it PASSes on correct evidence.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/grafana-live.sh"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  FIX_DIR="${WORK_DIR}/fixtures"
  STUB_LOG="${WORK_DIR}/commands.log"
  ARTIFACTS_DIR="${WORK_DIR}/artifacts"
  PROBE_TMP="${WORK_DIR}/tmp"
  mkdir -p "${STUB_DIR}" "${FIX_DIR}" "${ARTIFACTS_DIR}" "${PROBE_TMP}"
  : > "${STUB_LOG}"

  STUB_PASSWORD='s3cr3t-"pw\x'
  STUB_PODS="${FIX_DIR}/pods.json"
  STUB_CMS="${FIX_DIR}/configmaps.json"
  STUB_SECRET="${FIX_DIR}/secret.json"
  STUB_DASH="${FIX_DIR}/dashboard.json"
  export STUB_LOG STUB_PODS STUB_CMS STUB_SECRET STUB_DASH ARTIFACTS_DIR
  export STUB_EXPECTED_AUTH="user = \"admin:s3cr3t-\\\"pw\\\\x\""
  export TMPDIR="${PROBE_TMP}"
  export PATH="${STUB_DIR}:${PATH}"
  export NAMESPACE=sample RELEASE=sample KUBE_CONTEXT=kind-test
  export GRAFANA_SYNC_TIMEOUT=0

  write_pods true true grafana_dashboard
  write_configmaps 1 htm-sample-product-overview
  write_secret admin "${STUB_PASSWORD}"
  write_dashboard htm-sample-product-overview "Sample Product Overview" "Sample Product" true

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "${STUB_LOG}"
args=" $* "
case "${args}" in
  *" port-forward "*)
    echo "Forwarding from 127.0.0.1:${STUB_PF_PORT:-43123} -> 3000"
    exec sleep 300
    ;;
  *" get pods "*) cat "${STUB_PODS}" ;;
  *" get configmaps "*) cat "${STUB_CMS}" ;;
  *" get secret "*) [ -f "${STUB_SECRET}" ] || exit 1; cat "${STUB_SECRET}" ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 1 ;;
esac
STUB

  cat > "${STUB_DIR}/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'curl %s\n' "$*" >> "${STUB_LOG}"
out="" conf="" url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -K) conf="$2"; shift 2 ;;
    -w|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
authed=false
if [ -n "${conf}" ] && [ "$(cat "${conf}")" = "${STUB_EXPECTED_AUTH}" ]; then
  authed=true
fi
path="${url#http://127.0.0.1:*/}"
code=404 body='{"message":"not found"}'
case "/${path}" in
  /api/health) code=200 body='{"database":"ok"}' ;;
  /api/user)
    if [ "${authed}" = true ]; then code=200 body='{"login":"admin"}'; else code=401 body='{}'; fi ;;
  /api/dashboards/uid/htm-sample-product-overview)
    if [ -z "${conf}" ]; then code="${STUB_UNAUTH_CODE:-401}" body='{}'
    elif [ "${authed}" = true ]; then code="${STUB_DASH_CODE:-200}" body=$(cat "${STUB_DASH}")
    else code=401 body='{}'; fi ;;
  /api/dashboards/uid/*)
    if [ "${authed}" = true ]; then code="${STUB_MISSING_CODE:-404}"; else code=401; fi ;;
esac
printf '%s' "${body}" > "${out}"
printf '%s' "${code}"
STUB
  chmod +x "${STUB_DIR}/kubectl" "${STUB_DIR}/curl"
}

teardown() {
  rm -rf "${WORK_DIR}"
}

write_pods() {
  local grafana_ready="$1" sidecar_ready="$2" sidecar_label="$3"
  jq -n --argjson gr "${grafana_ready}" --argjson sr "${sidecar_ready}" --arg lbl "${sidecar_label}" '
    {items: [{metadata: {name: "grafana-abc"},
      spec: {containers: [{name: "grafana"},
        {name: "grafana-sc-dashboard", env: [{name: "LABEL", value: $lbl}]}]},
      status: {phase: "Running", containerStatuses: [
        {name: "grafana", ready: $gr}, {name: "grafana-sc-dashboard", ready: $sr}]}}]}' \
    > "${STUB_PODS}"
}

write_pods_without_sidecar() {
  jq -n '{items: [{metadata: {name: "grafana-abc"}, spec: {containers: [{name: "grafana"}]},
    status: {phase: "Running", containerStatuses: [{name: "grafana", ready: true}]}}]}' \
    > "${STUB_PODS}"
}

write_configmaps() {
  local count="$1" uid="$2"
  jq -n --argjson n "${count}" --arg uid "${uid}" '
    {items: [range(0; $n) | {metadata: {name: "sample-dashboard-\(.)", labels: {grafana_dashboard: "1"}},
      data: {"overview.json": ({uid: $uid, title: "Sample Product Overview"} | tojson)}}]}' \
    > "${STUB_CMS}"
}

write_secret() {
  local user="$1" pass="$2"
  jq -n --arg u "$(printf '%s' "${user}" | base64)" --arg p "$(printf '%s' "${pass}" | base64)" \
    '{data: {"admin-user": $u, "admin-password": $p}}' > "${STUB_SECRET}"
}

write_dashboard() {
  local uid="$1" title="$2" folder="$3" provisioned="$4"
  jq -n --arg uid "${uid}" --arg t "${title}" --arg f "${folder}" --argjson p "${provisioned}" \
    '{dashboard: {uid: $uid, title: $t}, meta: {folderTitle: $f, provisioned: $p}}' > "${STUB_DASH}"
}

assert_fail_with() {
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: "* ]]
  [[ "${output}" == *"$1"* ]]
  [[ "${output}" != *"PASS:"* ]]
}

@test "grafana probe PASSes on correct evidence and writes proof artifacts" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: Grafana serves sidecar-provisioned dashboard htm-sample-product-overview"* ]]
  [ -s "${ARTIFACTS_DIR}/grafana-proof/dashboard.json" ]
  [ -s "${ARTIFACTS_DIR}/grafana-proof/product-configmap.json" ]
  grep -qx 'dashboard_uid=htm-sample-product-overview' "${ARTIFACTS_DIR}/grafana-proof/summary.txt"
  grep -qx 'unauthenticated_status=401' "${ARTIFACTS_DIR}/grafana-proof/summary.txt"
  grep -qx 'unknown_uid_status=404' "${ARTIFACTS_DIR}/grafana-proof/summary.txt"
}

@test "grafana probe never prints or passes the admin password and removes its temp dir" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [ "$(grep -cF 's3cr3t' <<< "${output}" || true)" -eq 0 ]
  [ "$(grep -cF 's3cr3t' "${STUB_LOG}" || true)" -eq 0 ]
  [ "$(grep -rlF 's3cr3t' "${ARTIFACTS_DIR}" | wc -l | tr -d ' ')" -eq 0 ]
  [ "$(find "${PROBE_TMP}" -mindepth 1 | wc -l | tr -d ' ')" -eq 0 ]
  [ "$(grep -c -- ' -K ' "${STUB_LOG}")" -ge 3 ]
}

@test "grafana probe FAILs without ARTIFACTS_DIR" {
  run env -u ARTIFACTS_DIR bash "${PROBE}"
  assert_fail_with "ARTIFACTS_DIR"
}

@test "grafana probe FAILs when the dashboard sidecar container is missing" {
  write_pods_without_sidecar
  run bash "${PROBE}"
  assert_fail_with "grafana-sc-dashboard"
}

@test "grafana probe FAILs when the dashboard sidecar is not Ready" {
  write_pods true false grafana_dashboard
  run bash "${PROBE}"
  assert_fail_with "no Running Grafana pod"
}

@test "grafana probe FAILs when the sidecar watches a different label" {
  write_pods true true some_other_label
  run bash "${PROBE}"
  assert_fail_with "watches label 'some_other_label'"
}

@test "grafana probe FAILs when the product ships no labelled ConfigMap" {
  write_configmaps 0 htm-sample-product-overview
  run bash "${PROBE}"
  assert_fail_with "found 0"
}

@test "grafana probe FAILs when the ConfigMap holds the wrong uid" {
  write_configmaps 1 wrong-uid
  run bash "${PROBE}"
  assert_fail_with "uid(s) 'wrong-uid'"
}

@test "grafana probe FAILs when the admin Secret is missing" {
  rm -f "${STUB_SECRET}"
  run bash "${PROBE}"
  assert_fail_with "admin Secret grafana/grafana not found"
}

@test "grafana probe FAILs when the admin Secret credentials are wrong" {
  write_secret admin not-the-password
  run bash "${PROBE}"
  assert_fail_with "/api/user returned 401"
}

@test "grafana probe FAILs when the API serves the dashboard without auth" {
  export STUB_UNAUTH_CODE=200
  run bash "${PROBE}"
  assert_fail_with "expected 401"
}

@test "grafana probe FAILs when Grafana never serves the dashboard uid" {
  export STUB_DASH_CODE=404
  run bash "${PROBE}"
  assert_fail_with "returned 404 after 0s"
}

@test "grafana probe FAILs on the wrong dashboard title" {
  write_dashboard htm-sample-product-overview "Other Title" "Sample Product" true
  run bash "${PROBE}"
  assert_fail_with "title 'Other Title'"
}

@test "grafana probe FAILs on the wrong dashboard uid in the API response" {
  write_dashboard other-uid "Sample Product Overview" "Sample Product" true
  run bash "${PROBE}"
  assert_fail_with "dashboard uid 'other-uid'"
}

@test "grafana probe FAILs when the dashboard lands in the wrong folder" {
  write_dashboard htm-sample-product-overview "Sample Product Overview" "General" true
  run bash "${PROBE}"
  assert_fail_with "folder 'General'"
}

@test "grafana probe FAILs when the dashboard was not provisioned by the sidecar" {
  write_dashboard htm-sample-product-overview "Sample Product Overview" "Sample Product" false
  run bash "${PROBE}"
  assert_fail_with "not provisioned"
}

@test "grafana probe FAILs when an unknown uid is not 404" {
  export STUB_MISSING_CODE=200
  run bash "${PROBE}"
  assert_fail_with "expected 404"
}
