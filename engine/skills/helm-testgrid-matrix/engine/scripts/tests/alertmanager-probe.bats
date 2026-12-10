#!/usr/bin/env bats
# alertmanager-probe.bats — hermetic tests for chart-test/assertions/alertmanager-live.sh.
# kubectl is stubbed; each API answer comes from a JSON fixture that a test can break.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/alertmanager-live.sh"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  FIX="${WORK_DIR}/fixtures"
  STUB_LOG="${WORK_DIR}/commands.log"
  mkdir -p "${STUB_DIR}" "${FIX}" "${WORK_DIR}/artifacts"
  : > "${STUB_LOG}"
  export FIX STUB_LOG
  export PATH="${STUB_DIR}:${PATH}"
  export RELEASE=sample NAMESPACE=sample KUBE_CONTEXT=kind-test
  export ARTIFACTS_DIR="${WORK_DIR}/artifacts"
  export ALERTMANAGER_WAIT_SECONDS=2 ALERTMANAGER_POLL_SECONDS=1

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "${STUB_LOG}"
args=" $* "
serve() { [ -f "${FIX}/$1" ] || exit 1; cat "${FIX}/$1"; }
case "${args}" in
  *" get prometheusrule sample-incident-bridge "*) serve prometheusrule.json ;;
  *" get alertmanagerconfig sample-incident-bridge "*) serve alertmanagerconfig.json ;;
  *" --raw /api/v1/namespaces/monitoring/services/http:kps-prometheus:9090/proxy/api/v1/rules"*) serve prom-rules.json ;;
  *" --raw /api/v1/namespaces/monitoring/services/http:kps-alertmanager:9093/proxy/api/v2/alerts"*) serve am-alerts.json ;;
  *" --raw /api/v1/namespaces/sample/services/http:sample-incident-bridge:8080/proxy/received "*) serve received.json ;;
  *" logs deploy/sample-incident-bridge "*) echo "webhook receiver=sample/sample-incident-bridge/incident-bridge status=firing alerts=IncidentBridgeHeartbeat" ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "${STUB_DIR}/kubectl"

  cat > "${FIX}/prometheusrule.json" <<'JSON'
{"spec":{"groups":[{"name":"sample-incident-bridge.heartbeat","rules":[
  {"alert":"IncidentBridgeHeartbeat","expr":"vector(1)",
   "labels":{"severity":"info","product":"incident-bridge","namespace":"sample"}}]}]}}
JSON
  cat > "${FIX}/alertmanagerconfig.json" <<'JSON'
{"spec":{"route":{"receiver":"incident-bridge","groupBy":["alertname"],
  "matchers":[{"name":"product","value":"incident-bridge","matchType":"="}]},
 "receivers":[{"name":"incident-bridge","webhookConfigs":[
  {"url":"http://sample-incident-bridge.sample.svc:8080/alerts","sendResolved":true}]}]}}
JSON
  cat > "${FIX}/prom-rules.json" <<'JSON'
{"status":"success","data":{"groups":[{"name":"sample-incident-bridge.heartbeat","rules":[
  {"type":"alerting","name":"IncidentBridgeHeartbeat","state":"firing","health":"ok",
   "alerts":[{"state":"firing","labels":{"alertname":"IncidentBridgeHeartbeat","product":"incident-bridge","namespace":"sample"}}]}]}]}}
JSON
  cat > "${FIX}/am-alerts.json" <<'JSON'
[{"labels":{"alertname":"IncidentBridgeHeartbeat","product":"incident-bridge","namespace":"sample","severity":"info"},
  "status":{"state":"active"},
  "receivers":[{"name":"sample/sample-incident-bridge/incident-bridge"},{"name":"null"}]}]
JSON
  cat > "${FIX}/received.json" <<'JSON'
[{"receiver":"sample/sample-incident-bridge/incident-bridge","status":"firing",
  "alerts":[{"status":"firing","labels":{"alertname":"IncidentBridgeHeartbeat","product":"incident-bridge","namespace":"sample"}}]}]
JSON
}

teardown() {
  rm -rf "${WORK_DIR}"
}

# Rewrite one fixture with a jq filter.
mutate() {
  local file="${FIX}/$1" tmp
  tmp=$(mktemp)
  jq "$2" "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

@test "PASS when rule fires, Alertmanager routes to the product receiver and the webhook got the alert" {
  run "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: product webhook received firing IncidentBridgeHeartbeat (product=incident-bridge)"* ]]
  [ -s "${ARTIFACTS_DIR}/alertmanager-proof/receiver-payloads.json" ]
  [ -s "${ARTIFACTS_DIR}/alertmanager-proof/alertmanager-alerts.json" ]
  [ -s "${ARTIFACTS_DIR}/alertmanager-proof/prometheus-rules.json" ]
  # Read-only probe: it never creates, patches or deletes cluster objects.
  [ "$(grep -cE ' (apply|create|delete|patch|port-forward|run|exec) ' "${STUB_LOG}")" -eq 0 ]
}

@test "FAIL when the webhook receiver recorded nothing" {
  echo '[]' > "${FIX}/received.json"
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"receiver never recorded a firing IncidentBridgeHeartbeat"* ]]
}

@test "FAIL when the receiver endpoint is unreachable" {
  rm "${FIX}/received.json"
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"receiver never recorded"* ]]
}

@test "FAIL when the delivered alert has the wrong product label" {
  mutate received.json '.[0].alerts[0].labels.product = "someone-else"'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"receiver never recorded"* ]]
}

@test "FAIL when the delivered alert has the wrong alertname" {
  mutate received.json '.[0].alerts[0].labels.alertname = "Watchdog"'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"receiver never recorded"* ]]
}

@test "FAIL when the webhook payload came from another receiver" {
  mutate received.json '.[0].receiver = "monitoring/other/incident-bridge"'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"receiver never recorded"* ]]
}

@test "FAIL when the only delivery is a resolved notification" {
  mutate received.json '.[0].status = "resolved" | .[0].alerts[0].status = "resolved"'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"receiver never recorded"* ]]
}

@test "FAIL when Alertmanager routes the alert only to the null receiver" {
  mutate am-alerts.json '.[0].receivers = [{"name":"null"}]'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Alertmanager never listed IncidentBridgeHeartbeat active on receiver sample/sample-incident-bridge/incident-bridge"* ]]
}

@test "FAIL when Alertmanager has the alert suppressed, not active" {
  mutate am-alerts.json '.[0].status.state = "suppressed"'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Alertmanager never listed"* ]]
}

@test "FAIL when Prometheus does not report the rule firing" {
  mutate prom-rules.json '.data.groups[0].rules[0].state = "pending" | .data.groups[0].rules[0].alerts[0].state = "pending"'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Prometheus never reported IncidentBridgeHeartbeat"* ]]
}

@test "FAIL when the PrometheusRule is missing" {
  rm "${FIX}/prometheusrule.json"
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"PrometheusRule sample/sample-incident-bridge not found"* ]]
}

@test "FAIL when the rule alert lacks the namespace label that OnNamespace routing needs" {
  mutate prometheusrule.json 'del(.spec.groups[0].rules[0].labels.namespace)'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"PrometheusRule must define exactly one IncidentBridgeHeartbeat"* ]]
}

@test "FAIL when the AlertmanagerConfig webhook points somewhere else" {
  mutate alertmanagerconfig.json '.spec.receivers[0].webhookConfigs[0].url = "http://evil.example/alerts"'
  run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"AlertmanagerConfig must route product=incident-bridge"* ]]
}

@test "FAIL when ARTIFACTS_DIR is unavailable" {
  ARTIFACTS_DIR="${WORK_DIR}/missing" run "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ARTIFACTS_DIR must point"* ]]
}

