#!/usr/bin/env bats
# Hermetic tests for chart-test/assertions/kube-prometheus-stack-live.sh.
# kubectl is stubbed; the Prometheus API answers come from JSON files that each
# test shapes to be correct or wrong.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/kube-prometheus-stack-live.sh"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  mkdir -p "${STUB_DIR}" "${WORK_DIR}/artifacts"

  export NAMESPACE=sample RELEASE=sample
  export ARTIFACTS_DIR="${WORK_DIR}/artifacts"
  export KPS_PROBE_ATTEMPTS=1 KPS_PROBE_INTERVAL=0
  unset KUBE_CONTEXT REPORT_DIR
  export TARGETS_JSON="${WORK_DIR}/targets.json"
  export RULES_JSON="${WORK_DIR}/rules.json"
  export NGINX_JSON="${WORK_DIR}/nginx.json"
  export RECORD_JSON="${WORK_DIR}/record.json"
  export PROM_JSON="${WORK_DIR}/prom.json"
  export STUB_RELEASE_LABEL=kps STUB_API_FAIL=0
  export STUB_SM_NAMES=sample-storefront-web
  export STUB_PM_NAMES=sample-storefront-worker
  export STUB_PR_NAMES=sample-storefront
  export PATH="${STUB_DIR}:${PATH}"

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
args=" $* "
if [ "$1" = "--context" ]; then shift 2; args=" $* "; fi
case "${args}" in
  *" get --raw "*)
    [ "${STUB_API_FAIL}" -eq 0 ] || exit 1
    case "${args}" in
      *"/api/v1/targets"*) cat "${TARGETS_JSON}" ;;
      *"/api/v1/rules"*) cat "${RULES_JSON}" ;;
      *"query=nginx_up"*) cat "${NGINX_JSON}" ;;
      *"/api/v1/query"*) cat "${RECORD_JSON}" ;;
      *) exit 1 ;;
    esac
    ;;
  *" get prometheuses."*) cat "${PROM_JSON}" ;;
  *" get pods "*"component=web"*) printf '%s\n' sample-storefront-web-abc ;;
  *" get pods "*"component=worker"*) printf '%s\n' sample-storefront-worker-xyz ;;
  *"{.metadata.labels.release}"*) printf '%s' "${STUB_RELEASE_LABEL}" ;;
  *"{.spec.groups[0].name}"*) printf '%s' sample-storefront.rules ;;
  *"{.spec.groups[0].rules[0].record}"*) printf '%s' 'storefront:nginx_connections_active:sum' ;;
  *" get servicemonitors."*) [ -z "${STUB_SM_NAMES}" ] || printf '%s\n' ${STUB_SM_NAMES} ;;
  *" get podmonitors."*) [ -z "${STUB_PM_NAMES}" ] || printf '%s\n' ${STUB_PM_NAMES} ;;
  *" get prometheusrules."*) [ -z "${STUB_PR_NAMES}" ] || printf '%s\n' ${STUB_PR_NAMES} ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 2 ;;
esac
STUB
  chmod +x "${STUB_DIR}/kubectl"

  write_targets up up sample
  write_rules ok ok sample
  write_nginx 1 1
  write_record 1
  write_prom strict
}

teardown() {
  rm -rf "${WORK_DIR}"
}

# write_targets <web-health> <worker-health> <namespace>
write_targets() {
  cat > "${TARGETS_JSON}" <<EOF
{"status":"success","data":{"activeTargets":[
 {"scrapePool":"serviceMonitor/$3/sample-storefront-web/0","health":"$1","lastError":"",
  "scrapeUrl":"http://10.0.0.1:9113/metrics",
  "labels":{"namespace":"$3","pod":"sample-storefront-web-abc","job":"sample-storefront"}},
 {"scrapePool":"podMonitor/$3/sample-storefront-worker/0","health":"$2","lastError":"",
  "scrapeUrl":"http://10.0.0.2:9113/metrics",
  "labels":{"namespace":"$3","pod":"sample-storefront-worker-xyz","job":"sample/sample-storefront-worker"}},
 {"scrapePool":"serviceMonitor/monitoring/kps-prometheus/0","health":"up","lastError":"",
  "scrapeUrl":"http://10.0.0.3:9090/metrics",
  "labels":{"namespace":"monitoring","pod":"prometheus-kps-0","job":"kps-prometheus"}}
]}}
EOF
}

# write_rules <record-health> <alert-health> <file-namespace>
write_rules() {
  cat > "${RULES_JSON}" <<EOF
{"status":"success","data":{"groups":[
 {"name":"sample-storefront.rules",
  "file":"/etc/prometheus/rules/prometheus-kps-rulefiles-0/$3-sample-storefront-1234.yaml",
  "rules":[
   {"name":"storefront:nginx_connections_active:sum","type":"recording","health":"$1","lastError":""},
   {"name":"StorefrontNginxDown","type":"alerting","health":"$2","lastError":""}]}
]}}
EOF
}

# write_nginx <web-value> <worker-value>
write_nginx() {
  cat > "${NGINX_JSON}" <<EOF
{"status":"success","data":{"resultType":"vector","result":[
 {"metric":{"__name__":"nginx_up","namespace":"sample","pod":"sample-storefront-web-abc"},"value":[1,"$1"]},
 {"metric":{"__name__":"nginx_up","namespace":"sample","pod":"sample-storefront-worker-xyz"},"value":[1,"$2"]}
]}}
EOF
}

# write_prom <strict|permissive>: the selectors on the Prometheus custom resource
write_prom() {
  if [ "$1" = permissive ]; then
    printf '%s\n' '{"spec":{"serviceMonitorSelector":{},"podMonitorSelector":{},"ruleSelector":{}}}' > "${PROM_JSON}"
  else
    printf '%s\n' '{"spec":{"serviceMonitorSelector":{"matchLabels":{"release":"kps"}},"podMonitorSelector":{"matchLabels":{"release":"kps"}},"ruleSelector":{"matchLabels":{"release":"kps"}}}}' > "${PROM_JSON}"
  fi
}

# write_control_targets: only the kps self-monitoring target, no product target
write_control_targets() {
  cat > "${TARGETS_JSON}" <<EOF
{"status":"success","data":{"activeTargets":[
 {"scrapePool":"serviceMonitor/monitoring/kps-prometheus/0","health":"up","lastError":"",
  "scrapeUrl":"http://10.0.0.3:9090/metrics",
  "labels":{"namespace":"monitoring","pod":"prometheus-kps-0","job":"kps-prometheus"}}
]}}
EOF
}

# write_no_nginx / write_no_rules: Prometheus knows no product series and no rule group
write_no_nginx() {
  printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}' > "${NGINX_JSON}"
}
write_no_rules() {
  printf '%s\n' '{"status":"success","data":{"groups":[]}}' > "${RULES_JSON}"
}

# write_record <series-count: 0|1>
write_record() {
  if [ "$1" -eq 0 ]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}' > "${RECORD_JSON}"
  else
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{"namespace":"sample"},"value":[1,"2"]}]}}' > "${RECORD_JSON}"
  fi
}

@test "kps probe: PASS when both monitors are up, nginx_up=1 and the rule group is ok" {
  run bash "${PROBE}"
  echo "${output}"
  [ "${status}" -eq 0 ]
  echo "${output}" | grep -q 'PASS: serviceMonitor/sample/sample-storefront-web/0 up for web pods: sample-storefront-web-abc'
  echo "${output}" | grep -q 'PASS: podMonitor/sample/sample-storefront-worker/0 up for worker pods: sample-storefront-worker-xyz'
  echo "${output}" | grep -q 'PASS: rule group sample-storefront.rules loaded'
  [ "$(jq length "${ARTIFACTS_DIR}/kube-prometheus-stack/targets-sample.json")" -eq 2 ]
  [ -s "${ARTIFACTS_DIR}/kube-prometheus-stack/rules-sample-storefront.rules.json" ]
  [ -s "${ARTIFACTS_DIR}/kube-prometheus-stack/query-recording-rule.json" ]
}

@test "kps probe: FAIL when the ServiceMonitor target is down" {
  write_targets down up sample
  run bash "${PROBE}"
  echo "${output}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'FAIL: product ServiceMonitor/PodMonitor targets are not all health=up'
}

@test "kps probe: FAIL when the PodMonitor target is down" {
  write_targets up down sample
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'FAIL: product ServiceMonitor/PodMonitor targets are not all health=up'
}

@test "kps probe: FAIL when up targets exist only outside the product namespace" {
  write_targets up up other
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'targets are not all health=up'
}

@test "kps probe: FAIL when the product objects miss the release selector label" {
  export STUB_RELEASE_LABEL=""
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q "selector trap"
}

@test "kps probe: FAIL when the product renders no PodMonitor" {
  export STUB_PM_NAMES=""
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'expected exactly 1 product podmonitors.monitoring.coreos.com in ns/sample, found 0'
}

@test "kps probe: FAIL when nginx_up is 0 for a product pod" {
  write_nginx 1 0
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'nginx_up==1 pods'
}

@test "kps probe: FAIL when a product rule has health err" {
  write_rules ok err sample
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'FAIL: PrometheusRule group sample-storefront.rules'
}

@test "kps probe: FAIL when the rule group comes from another namespace's PrometheusRule" {
  write_rules ok ok other
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'FAIL: PrometheusRule group sample-storefront.rules'
}

@test "kps probe: FAIL when the recording rule returns no series" {
  write_record 0
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'FAIL: recording rule storefront:nginx_connections_active:sum returned no series'
}

@test "kps probe: FAIL when the Prometheus API is unreachable" {
  export STUB_API_FAIL=1
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'Prometheus API unreachable'
}

@test "kps probe: strict mode prints ASSERTION_RESULT lines" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  echo "${output}" | grep -q '^ASSERTION_RESULT: PASS$'
  echo "${output}" | grep -q '^ASSERTION_DEPTH: L3$'
  write_targets down up sample
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q '^ASSERTION_RESULT: FAIL$'
}

@test "kps probe: FAIL for an unknown selector mode" {
  export KPS_SELECTOR_MODE=lenient
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q "unknown KPS_SELECTOR_MODE 'lenient'"
}

@test "kps probe permissive: PASS when the unlabelled product is up under empty selectors" {
  export KPS_SELECTOR_MODE=permissive STUB_RELEASE_LABEL=""
  write_prom permissive
  run bash "${PROBE}"
  echo "${output}"
  [ "${status}" -eq 0 ]
  echo "${output}" | grep -q 'carry no release label'
  echo "${output}" | grep -q 'match mode permissive'
  echo "${output}" | grep -q 'PASS: serviceMonitor/sample/sample-storefront-web/0 up for web pods'
  echo "${output}" | grep -q '^ASSERTION_RESULT: PASS$'
}

@test "kps probe permissive: FAIL when the product objects carry the release label" {
  export KPS_SELECTOR_MODE=permissive
  write_prom permissive
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'needs the unlabelled object'
}

@test "kps probe permissive: FAIL when Prometheus still has the strict selectors" {
  export KPS_SELECTOR_MODE=permissive STUB_RELEASE_LABEL=""
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'serviceMonitorSelector is .*not the permissive selector'
}

@test "kps probe permissive: FAIL when the unlabelled product is not scraped" {
  export KPS_SELECTOR_MODE=permissive STUB_RELEASE_LABEL=""
  write_prom permissive
  write_control_targets
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'targets are not all health=up'
}

@test "kps probe strict-unlabelled: PASS when strict Prometheus shows no product series" {
  export KPS_SELECTOR_MODE=strict-unlabelled STUB_RELEASE_LABEL="" KPS_ABSENCE_POLLS=2
  write_control_targets
  write_no_nginx
  write_no_rules
  run bash "${PROBE}"
  echo "${output}"
  [ "${status}" -eq 0 ]
  echo "${output}" | grep -q 'PASS: Prometheus scrapes its own targets'
  echo "${output}" | grep -q 'PASS: no nginx_up series for ns/sample'
  echo "${output}" | grep -q 'PASS: no rule group from sample/sample-storefront'
  echo "${output}" | grep -q '^ASSERTION_RESULT: PASS$'
  [ "$(jq length "${ARTIFACTS_DIR}/kube-prometheus-stack/targets-sample.json")" -eq 0 ]
}

@test "kps probe strict-unlabelled: FAIL when a product target appears" {
  export KPS_SELECTOR_MODE=strict-unlabelled STUB_RELEASE_LABEL=""
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'strict Prometheus scrapes unlabelled product targets'
}

@test "kps probe strict-unlabelled: FAIL when Prometheus has no up target (empty result proves nothing)" {
  export KPS_SELECTOR_MODE=strict-unlabelled STUB_RELEASE_LABEL=""
  printf '%s\n' '{"status":"success","data":{"activeTargets":[]}}' > "${TARGETS_JSON}"
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'Prometheus shows no up target'
}

@test "kps probe strict-unlabelled: FAIL when the Prometheus API is unreachable" {
  export KPS_SELECTOR_MODE=strict-unlabelled STUB_RELEASE_LABEL="" STUB_API_FAIL=1
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'Prometheus shows no up target'
}

@test "kps probe strict-unlabelled: FAIL when Prometheus has permissive selectors" {
  export KPS_SELECTOR_MODE=strict-unlabelled STUB_RELEASE_LABEL=""
  write_prom permissive
  write_control_targets
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'not the strict-unlabelled selector'
}

@test "kps probe strict-unlabelled: FAIL when nginx_up series exist for the product" {
  export KPS_SELECTOR_MODE=strict-unlabelled STUB_RELEASE_LABEL="" KPS_ABSENCE_POLLS=1
  write_control_targets
  write_no_rules
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'nginx_up series exist for ns/sample'
}

@test "kps probe strict-unlabelled: FAIL when the product rule group is loaded" {
  export KPS_SELECTOR_MODE=strict-unlabelled STUB_RELEASE_LABEL="" KPS_ABSENCE_POLLS=1
  write_control_targets
  write_no_nginx
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'a rule group from sample/sample-storefront is loaded'
}

@test "kps probe: FAIL without an evidence directory" {
  unset ARTIFACTS_DIR
  run bash "${PROBE}"
  [ "${status}" -eq 1 ]
  echo "${output}" | grep -q 'refusing to run without an evidence directory'
}
