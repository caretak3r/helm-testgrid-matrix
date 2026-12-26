#!/usr/bin/env bash
# kube-prometheus-stack live (L3) assertion.
# Proves, through the Prometheus HTTP API (API-server service proxy, no port-forward):
#   1. the product ServiceMonitor scrape pool has health "up" targets for every
#      product web pod, and the product PodMonitor scrape pool has health "up"
#      targets for every product worker pod;
#   2. nginx_up from the product exporters is 1 for every product pod;
#   3. the product PrometheusRule group is loaded with health "ok" and its
#      recording rule returns a series for the product namespace.
# All checks filter on the product namespace, so kps self-monitoring targets
# cannot change the verdict.
# Selector modes (KPS_SELECTOR_MODE, default strict):
#   strict             kps default selectors; the product objects carry release=<kps release>.
#                      Checks 1-3 above.
#   permissive         kps *SelectorNilUsesHelmValues=false (empty selectors); the product
#                      objects carry NO release label. Checks 1-3 above must still pass.
#   strict-unlabelled  kps default selectors; the product objects carry NO release label.
#                      Prometheus must stay healthy and show no product target, no product
#                      nginx_up series and no product rule group (negative control).
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, REPORT_DIR, ARTIFACTS_DIR
# Optional: KPS_NAMESPACE (monitoring), KPS_RELEASE (kps), KPS_PROMETHEUS_SERVICE
#           (kps-prometheus), KPS_PROMETHEUS_PORT (http-web), KPS_PROMETHEUS_NAME (KPS_RELEASE),
#           KPS_PROBE_ATTEMPTS (60), KPS_PROBE_INTERVAL (5), KPS_ABSENCE_POLLS (12)
# Creates no cluster objects.
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
KPS_NS="${KPS_NAMESPACE:-monitoring}"
KPS_RELEASE="${KPS_RELEASE:-kps}"
PROM_SVC="${KPS_PROMETHEUS_SERVICE:-kps-prometheus}"
PROM_PORT="${KPS_PROMETHEUS_PORT:-http-web}"
ATTEMPTS="${KPS_PROBE_ATTEMPTS:-60}"
INTERVAL="${KPS_PROBE_INTERVAL:-5}"
MODE="${KPS_SELECTOR_MODE:-strict}"
PROM_NAME="${KPS_PROMETHEUS_NAME:-${KPS_RELEASE}}"
ABSENCE_POLLS="${KPS_ABSENCE_POLLS:-12}"
case "${MODE}" in
  strict | permissive | strict-unlabelled) ;;
  *)
    echo "ASSERTION_RESULT: FAIL"
    echo "FAIL: unknown KPS_SELECTOR_MODE '${MODE}' (strict, permissive or strict-unlabelled)" >&2
    exit 1
    ;;
esac

EVIDENCE_DIR="${ARTIFACTS_DIR:-${REPORT_DIR:-}}"
if [ -z "${EVIDENCE_DIR}" ]; then
  echo "FAIL: neither ARTIFACTS_DIR nor REPORT_DIR is set; refusing to run without an evidence directory" >&2
  exit 1
fi
EVIDENCE_DIR="${EVIDENCE_DIR}/kube-prometheus-stack"
mkdir -p "${EVIDENCE_DIR}"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

fail() {
  echo "ASSERTION_RESULT: FAIL"
  echo "FAIL: $*" >&2
  exit 1
}

# GET a Prometheus API path through the API-server service proxy.
prom_get() {
  kctl get --raw "/api/v1/namespaces/${KPS_NS}/services/${PROM_SVC}:${PROM_PORT}/proxy$1"
}

uri_encode() { jq -rn --arg v "$1" '$v|@uri'; }

# Exactly one product object of a kind, carrying the kps selector label.
product_object() {
  local kind="$1" names count
  names=$(kctl -n "${NS}" get "${kind}" -l "app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}') \
    || fail "could not list ${kind} in ns/${NS} (CRD missing?)"
  count=$(printf '%s' "${names}" | grep -c . || true)
  [ "${count}" -eq 1 ] || fail "expected exactly 1 product ${kind} in ns/${NS}, found ${count}"
  local label
  label=$(kctl -n "${NS}" get "${kind}" "${names}" -o jsonpath='{.metadata.labels.release}')
  if [ "${MODE}" = strict ]; then
    if [ "${label}" != "${KPS_RELEASE}" ]; then
      fail "${kind}/${names} has label release='${label}', kps selects only release=${KPS_RELEASE} (selector trap)"
    fi
  elif [ -n "${label}" ]; then
    fail "${kind}/${names} has label release='${label}', mode ${MODE} needs the unlabelled object"
  fi
  printf '%s\n' "${names}"
}

# The Prometheus CR must carry the selectors that the mode claims, so a wrong kps
# install cannot turn the scenario into a different proof.
check_selectors() {
  local prom_json field
  prom_json=$(kctl -n "${KPS_NS}" get prometheuses.monitoring.coreos.com "${PROM_NAME}" -o json) \
    || fail "could not read Prometheus/${PROM_NAME} in ns/${KPS_NS}"
  for field in serviceMonitorSelector podMonitorSelector ruleSelector; do
    printf '%s' "${prom_json}" | jq -e --arg f "${field}" --arg m "${MODE}" --arg r "${KPS_RELEASE}" '
      .spec[$f] as $s
      | if $m == "permissive" then $s == {} else $s.matchLabels.release == $r end' >/dev/null \
      || fail "Prometheus/${PROM_NAME} ${field} is $(printf '%s' "${prom_json}" | jq -c ".spec.${field}"), not the ${MODE} selector"
  done
  echo "PASS: Prometheus/${PROM_NAME} serviceMonitorSelector, podMonitorSelector and ruleSelector match mode ${MODE}"
}

pod_names() {
  kctl -n "${NS}" get pods \
    -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=$1" \
    --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort
}

echo "==> Product Prometheus Operator objects in ns/${NS} (selector mode ${MODE})"
SM_NAME=$(product_object servicemonitors.monitoring.coreos.com)
PM_NAME=$(product_object podmonitors.monitoring.coreos.com)
PR_NAME=$(product_object prometheusrules.monitoring.coreos.com)
if [ "${MODE}" = strict ]; then
  echo "PASS: ServiceMonitor/${SM_NAME}, PodMonitor/${PM_NAME}, PrometheusRule/${PR_NAME} carry release=${KPS_RELEASE}"
else
  echo "PASS: ServiceMonitor/${SM_NAME}, PodMonitor/${PM_NAME}, PrometheusRule/${PR_NAME} carry no release label"
  check_selectors
fi

SM_POOL="serviceMonitor/${NS}/${SM_NAME}/0"
PM_POOL="podMonitor/${NS}/${PM_NAME}/0"
RULE_GROUP=$(kctl -n "${NS}" get prometheusrules.monitoring.coreos.com "${PR_NAME}" \
  -o jsonpath='{.spec.groups[0].name}')
RECORD=$(kctl -n "${NS}" get prometheusrules.monitoring.coreos.com "${PR_NAME}" \
  -o jsonpath='{.spec.groups[0].rules[0].record}')
[ -n "${RULE_GROUP}" ] || fail "PrometheusRule/${PR_NAME} has no rule group"
[ -n "${RECORD}" ] || fail "PrometheusRule/${PR_NAME} first rule is not a recording rule"

WEB_PODS=$(pod_names web)
WORKER_PODS=$(pod_names worker)
[ -n "${WEB_PODS}" ] || fail "no Running product web pods in ns/${NS}"
[ -n "${WORKER_PODS}" ] || fail "no Running product worker pods in ns/${NS}"
ALL_PODS=$(printf '%s\n%s\n' "${WEB_PODS}" "${WORKER_PODS}" | sort)
printf '%s\n' "${ALL_PODS}" > "${EVIDENCE_DIR}/product-pods.txt"

# Up target pods of one scrape pool, restricted to the product namespace.
up_pods() {
  jq -r --arg ns "${NS}" --arg pool "$2" '
    .data.activeTargets[]
    | select(.labels.namespace == $ns and .scrapePool == $pool and .health == "up")
    | .labels.pod' "$1" | sort -u
}

# Negative control: the unlabelled product must stay invisible to a strict Prometheus.
if [ "${MODE}" = strict-unlabelled ]; then
  echo "==> Positive control: Prometheus answers and scrapes a target (${ATTEMPTS} x ${INTERVAL}s)"
  control_ok=0
  for i in $(seq 1 "${ATTEMPTS}"); do
    if prom_get "/api/v1/targets?state=active" 2>/dev/null \
       | jq -e '[.data.activeTargets[]? | select(.health == "up")] | length >= 1' >/dev/null 2>&1; then
      control_ok=1
      break
    fi
    echo "  Prometheus has no up target yet ($i/${ATTEMPTS})"
    sleep "${INTERVAL}"
  done
  [ "${control_ok}" -eq 1 ] || fail "Prometheus shows no up target: an empty product result would prove nothing"
  echo "PASS: Prometheus scrapes its own targets"

  echo "==> Absence window: no product target (${ABSENCE_POLLS} x ${INTERVAL}s)"
  TARGETS_RAW="${EVIDENCE_DIR}/targets-raw.json"
  for i in $(seq 1 "${ABSENCE_POLLS}"); do
    prom_get "/api/v1/targets?state=active" > "${TARGETS_RAW}" 2>/dev/null \
      || fail "Prometheus API unreachable: absence of product targets proves nothing"
    SEEN=$(jq -c --arg ns "${NS}" '[.data.activeTargets[]? | select(.labels.namespace == $ns)
      | {scrapePool, health, pod: .labels.pod}]' "${TARGETS_RAW}")
    [ "${SEEN}" = "[]" ] || fail "strict Prometheus scrapes unlabelled product targets: ${SEEN}"
    sleep "${INTERVAL}"
  done
  jq --arg ns "${NS}" '[.data.activeTargets[]? | select(.labels.namespace == $ns)]' "${TARGETS_RAW}" \
    > "${EVIDENCE_DIR}/targets-${NS}.json"
  rm -f "${TARGETS_RAW}"
  echo "PASS: no ${SM_POOL} and no ${PM_POOL} target for ${ABSENCE_POLLS} polls"

  prom_get "/api/v1/query?query=$(uri_encode "nginx_up{namespace=\"${NS}\"}")" > "${EVIDENCE_DIR}/query-nginx_up.json" \
    || fail "Prometheus query nginx_up failed"
  jq -e '(.data.result | length) == 0' "${EVIDENCE_DIR}/query-nginx_up.json" >/dev/null \
    || fail "nginx_up series exist for ns/${NS} although the product is unlabelled"
  echo "PASS: no nginx_up series for ns/${NS}"

  prom_get "/api/v1/rules" > "${EVIDENCE_DIR}/rules-all.json" || fail "Prometheus rules query failed"
  jq -e --arg f "${NS}-${PR_NAME}-" '[.data.groups[]? | select(.file | contains($f))] | length == 0' \
    "${EVIDENCE_DIR}/rules-all.json" >/dev/null \
    || fail "a rule group from ${NS}/${PR_NAME} is loaded although the product is unlabelled"
  echo "PASS: no rule group from ${NS}/${PR_NAME}"

  echo "PASS: strict kube-prometheus-stack ignores the unlabelled product ServiceMonitor, PodMonitor and PrometheusRule (evidence: ${EVIDENCE_DIR})"
  echo "ASSERTION_RESULT: PASS"
  echo "ASSERTION_DEPTH: L3"
  exit 0
fi

echo "==> Waiting for product targets health=up in Prometheus (${ATTEMPTS} x ${INTERVAL}s)"
TARGETS_RAW="${EVIDENCE_DIR}/targets-raw.json"
TARGETS="${EVIDENCE_DIR}/targets-${NS}.json"
targets_ok=0
for i in $(seq 1 "${ATTEMPTS}"); do
  if prom_get "/api/v1/targets?state=active" > "${TARGETS_RAW}" 2>/dev/null \
     && [ "$(jq -r '.status // empty' "${TARGETS_RAW}" 2>/dev/null)" = "success" ]; then
    if [ "$(up_pods "${TARGETS_RAW}" "${SM_POOL}")" = "${WEB_PODS}" ] \
       && [ "$(up_pods "${TARGETS_RAW}" "${PM_POOL}")" = "${WORKER_PODS}" ]; then
      targets_ok=1
      break
    fi
  fi
  echo "  targets not ready yet ($i/${ATTEMPTS})"
  sleep "${INTERVAL}"
done

if [ -s "${TARGETS_RAW}" ] && jq -e . "${TARGETS_RAW}" >/dev/null 2>&1; then
  jq --arg ns "${NS}" '[.data.activeTargets[]? | select(.labels.namespace == $ns)
    | {scrapePool, health, lastError, pod: .labels.pod, job: .labels.job, scrapeUrl}]' \
    "${TARGETS_RAW}" > "${TARGETS}"
fi
rm -f "${TARGETS_RAW}"

if [ "${targets_ok}" -ne 1 ]; then
  echo "Product-namespace targets seen by Prometheus:" >&2
  cat "${TARGETS}" >&2 2>/dev/null || echo "  (none: Prometheus API unreachable)" >&2
  echo "Expected web pods via ${SM_POOL}: ${WEB_PODS//$'\n'/ }" >&2
  echo "Expected worker pods via ${PM_POOL}: ${WORKER_PODS//$'\n'/ }" >&2
  fail "product ServiceMonitor/PodMonitor targets are not all health=up"
fi
echo "PASS: ${SM_POOL} up for web pods: ${WEB_PODS//$'\n'/ }"
echo "PASS: ${PM_POOL} up for worker pods: ${WORKER_PODS//$'\n'/ }"

echo "==> Querying nginx_up for ns/${NS}"
NGINX_UP="${EVIDENCE_DIR}/query-nginx_up.json"
prom_get "/api/v1/query?query=$(uri_encode "nginx_up{namespace=\"${NS}\"}")" > "${NGINX_UP}" \
  || fail "Prometheus query nginx_up failed"
UP_PODS=$(jq -r '.data.result[]? | select(.value[1] == "1") | .metric.pod' "${NGINX_UP}" | sort -u)
if [ "${UP_PODS}" != "${ALL_PODS}" ]; then
  fail "nginx_up==1 pods (${UP_PODS//$'\n'/ }) do not match product pods (${ALL_PODS//$'\n'/ })"
fi
echo "PASS: nginx_up=1 for every product pod"

echo "==> Waiting for rule group ${RULE_GROUP} health=ok"
RULES_RAW="${EVIDENCE_DIR}/rules-raw.json"
RULES="${EVIDENCE_DIR}/rules-${RULE_GROUP}.json"
RULE_FILE_TAG="${NS}-${PR_NAME}-"
rules_ok=0
for i in $(seq 1 "${ATTEMPTS}"); do
  if prom_get "/api/v1/rules" > "${RULES_RAW}" 2>/dev/null \
     && jq -e --arg g "${RULE_GROUP}" --arg f "${RULE_FILE_TAG}" '
       [.data.groups[]? | select(.name == $g and (.file | contains($f)))] as $m
       | ($m | length) == 1 and ($m[0].rules | length) > 0
         and all($m[0].rules[]; .health == "ok")' "${RULES_RAW}" >/dev/null 2>&1; then
    rules_ok=1
    break
  fi
  echo "  rule group not loaded/evaluated yet ($i/${ATTEMPTS})"
  sleep "${INTERVAL}"
done
if [ -s "${RULES_RAW}" ] && jq -e . "${RULES_RAW}" >/dev/null 2>&1; then
  jq --arg g "${RULE_GROUP}" '[.data.groups[]? | select(.name == $g)
    | {name, file, rules: [.rules[] | {name, type, health, lastError}]}]' \
    "${RULES_RAW}" > "${RULES}"
fi
rm -f "${RULES_RAW}"
if [ "${rules_ok}" -ne 1 ]; then
  echo "Matching rule groups:" >&2
  cat "${RULES}" >&2 2>/dev/null || echo "  (none: Prometheus API unreachable)" >&2
  fail "PrometheusRule group ${RULE_GROUP} from ${NS}/${PR_NAME} is not loaded with every rule health=ok"
fi
echo "PASS: rule group ${RULE_GROUP} loaded from ${NS}/${PR_NAME}, every rule health=ok"

echo "==> Querying recording rule ${RECORD}"
RECORD_OUT="${EVIDENCE_DIR}/query-recording-rule.json"
record_ok=0
for i in $(seq 1 "${ATTEMPTS}"); do
  if prom_get "/api/v1/query?query=$(uri_encode "${RECORD}{namespace=\"${NS}\"}")" > "${RECORD_OUT}" 2>/dev/null \
     && jq -e '(.data.result | length) >= 1' "${RECORD_OUT}" >/dev/null 2>&1; then
    record_ok=1
    break
  fi
  echo "  recording rule has no series yet ($i/${ATTEMPTS})"
  sleep "${INTERVAL}"
done
[ "${record_ok}" -eq 1 ] || fail "recording rule ${RECORD} returned no series for ns/${NS}"
echo "PASS: recording rule ${RECORD} returns a series for ns/${NS}"

echo "PASS: kube-prometheus-stack scrapes the product ServiceMonitor and PodMonitor and loads its PrometheusRule (evidence: ${EVIDENCE_DIR})"
echo "ASSERTION_RESULT: PASS"
echo "ASSERTION_DEPTH: L3"
