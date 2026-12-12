#!/usr/bin/env bash
# Alertmanager live probe (L3): product alert delivered to the product webhook.
#
# Proves the whole path rule -> Prometheus -> Alertmanager route -> webhook:
#   1. The product PrometheusRule defines the heartbeat alert with the product
#      label, and the product AlertmanagerConfig sends it to the product
#      receiver Service.
#   2. Prometheus reports the alert rule as firing.
#   3. Alertmanager lists the alert as active on the product receiver
#      (<namespace>/<AlertmanagerConfig>/<receiver>).
#   4. The product receiver recorded a firing webhook payload from that
#      receiver whose alerts carry the exact alertname and product label.
# Steps 2-4 must all hold within ALERTMANAGER_WAIT_SECONDS.
#
# All HTTP calls go through the API server Service proxy (kubectl get --raw),
# so the probe creates no port-forwards, pods or other objects.
#
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, ARTIFACTS_DIR
# Optional: ALERTMANAGER_NAMESPACE, ALERTMANAGER_SERVICE, ALERTMANAGER_PORT,
#           PROMETHEUS_SERVICE, PROMETHEUS_PORT, RECEIVER_SERVICE,
#           RECEIVER_PORT, ALERT_NAME, PRODUCT_LABEL,
#           ALERTMANAGER_WAIT_SECONDS, ALERTMANAGER_POLL_SECONDS
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
MON_NS="${ALERTMANAGER_NAMESPACE:-monitoring}"
AM_SVC="${ALERTMANAGER_SERVICE:-kps-alertmanager}"
AM_PORT="${ALERTMANAGER_PORT:-9093}"
PROM_SVC="${PROMETHEUS_SERVICE:-kps-prometheus}"
PROM_PORT="${PROMETHEUS_PORT:-9090}"
OBJ_NAME="${RECEIVER_SERVICE:-${RELEASE}-incident-bridge}"
RECEIVER_PORT="${RECEIVER_PORT:-8080}"
ALERT_NAME="${ALERT_NAME:-IncidentBridgeHeartbeat}"
PRODUCT_LABEL="${PRODUCT_LABEL:-incident-bridge}"
WAIT_SECONDS="${ALERTMANAGER_WAIT_SECONDS:-300}"
POLL_SECONDS="${ALERTMANAGER_POLL_SECONDS:-10}"
RECEIVER_NAME="incident-bridge"
AM_RECEIVER="${NS}/${OBJ_NAME}/${RECEIVER_NAME}"
WEBHOOK_URL="http://${OBJ_NAME}.${NS}.svc:${RECEIVER_PORT}/alerts"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }
svc_get() { # <namespace> <service> <port> <path>
  kctl get --raw "/api/v1/namespaces/$1/services/http:$2:$3/proxy$4"
}
fail() { echo "FAIL: $*" >&2; exit 1; }

if [ -z "${ARTIFACTS_DIR:-}" ] || [ ! -d "${ARTIFACTS_DIR}" ]; then
  fail "ARTIFACTS_DIR must point to the current scenario's existing artifacts directory"
fi
PROOF_DIR="${ARTIFACTS_DIR}/alertmanager-proof"
mkdir -p "${PROOF_DIR}"

echo "==> Checking product PrometheusRule ${NS}/${OBJ_NAME}"
kctl -n "${NS}" get prometheusrule "${OBJ_NAME}" -o json > "${PROOF_DIR}/prometheusrule.json" \
  || fail "PrometheusRule ${NS}/${OBJ_NAME} not found"
RULES=$(jq --arg a "${ALERT_NAME}" --arg p "${PRODUCT_LABEL}" --arg ns "${NS}" \
  '[.spec.groups[]?.rules[]? | select(.alert == $a and .labels.product == $p and .labels.namespace == $ns)] | length' \
  "${PROOF_DIR}/prometheusrule.json")
[ "${RULES}" -eq 1 ] \
  || fail "PrometheusRule must define exactly one ${ALERT_NAME} with product=${PRODUCT_LABEL}, namespace=${NS} (found ${RULES})"
echo "PASS: PrometheusRule defines ${ALERT_NAME} (product=${PRODUCT_LABEL}, namespace=${NS})"

echo "==> Checking product AlertmanagerConfig ${NS}/${OBJ_NAME}"
kctl -n "${NS}" get alertmanagerconfig "${OBJ_NAME}" -o json > "${PROOF_DIR}/alertmanagerconfig.json" \
  || fail "AlertmanagerConfig ${NS}/${OBJ_NAME} not found"
ROUTED=$(jq --arg r "${RECEIVER_NAME}" --arg p "${PRODUCT_LABEL}" --arg url "${WEBHOOK_URL}" '
  (.spec.route.receiver == $r)
  and ([.spec.route.matchers[]? | select(.name == "product" and .value == $p and ((.matchType // "=") == "="))] | length == 1)
  and ([.spec.receivers[]? | select(.name == $r) | .webhookConfigs[]? | select(.url == $url)] | length == 1)
' "${PROOF_DIR}/alertmanagerconfig.json")
[ "${ROUTED}" = "true" ] \
  || fail "AlertmanagerConfig must route product=${PRODUCT_LABEL} to receiver ${RECEIVER_NAME} at ${WEBHOOK_URL}"
echo "PASS: AlertmanagerConfig routes product=${PRODUCT_LABEL} to ${WEBHOOK_URL}"

echo "==> Waiting up to ${WAIT_SECONDS}s for rule -> Alertmanager -> webhook delivery"
deadline=$((SECONDS + WAIT_SECONDS))
prom_ok=0
am_ok=0
hook_ok=0
while :; do
  if svc_get "${MON_NS}" "${PROM_SVC}" "${PROM_PORT}" "/api/v1/rules?type=alert" \
       > "${PROOF_DIR}/prometheus-rules.json" 2>/dev/null; then
    prom_ok=$(jq --arg a "${ALERT_NAME}" --arg p "${PRODUCT_LABEL}" '
      [.data.groups[]?.rules[]? | select(.type == "alerting" and .name == $a and .state == "firing")
        | .alerts[]? | select(.labels.product == $p and .state == "firing")] | length' \
      "${PROOF_DIR}/prometheus-rules.json" 2>/dev/null || echo 0)
  fi

  if svc_get "${MON_NS}" "${AM_SVC}" "${AM_PORT}" "/api/v2/alerts?active=true" \
       > "${PROOF_DIR}/alertmanager-alerts.json" 2>/dev/null; then
    am_ok=$(jq --arg a "${ALERT_NAME}" --arg p "${PRODUCT_LABEL}" --arg ns "${NS}" --arg r "${AM_RECEIVER}" '
      [.[]? | select(.labels.alertname == $a and .labels.product == $p and .labels.namespace == $ns
                     and .status.state == "active" and ([.receivers[]?.name] | index($r)) != null)] | length' \
      "${PROOF_DIR}/alertmanager-alerts.json" 2>/dev/null || echo 0)
  fi

  if svc_get "${NS}" "${OBJ_NAME}" "${RECEIVER_PORT}" "/received" \
       > "${PROOF_DIR}/receiver-payloads.json" 2>/dev/null; then
    hook_ok=$(jq --arg a "${ALERT_NAME}" --arg p "${PRODUCT_LABEL}" --arg r "${AM_RECEIVER}" '
      [.[]? | select(.receiver == $r and .status == "firing")
        | .alerts[]? | select(.status == "firing" and .labels.alertname == $a and .labels.product == $p)] | length' \
      "${PROOF_DIR}/receiver-payloads.json" 2>/dev/null || echo 0)
  fi

  echo "  prometheus firing=${prom_ok} alertmanager active-on-receiver=${am_ok} webhook delivered=${hook_ok}"
  if [ "${prom_ok}" -ge 1 ] && [ "${am_ok}" -ge 1 ] && [ "${hook_ok}" -ge 1 ]; then
    break
  fi
  if [ "${SECONDS}" -ge "${deadline}" ]; then
    kctl -n "${NS}" logs "deploy/${OBJ_NAME}" --tail=200 > "${PROOF_DIR}/receiver.log" 2>&1 || true
    [ "${prom_ok}" -ge 1 ] || echo "FAIL: Prometheus never reported ${ALERT_NAME} (product=${PRODUCT_LABEL}) firing" >&2
    [ "${am_ok}" -ge 1 ] || echo "FAIL: Alertmanager never listed ${ALERT_NAME} active on receiver ${AM_RECEIVER}" >&2
    [ "${hook_ok}" -ge 1 ] || echo "FAIL: receiver never recorded a firing ${ALERT_NAME} (product=${PRODUCT_LABEL}) payload from ${AM_RECEIVER}" >&2
    fail "alert delivery not proven within ${WAIT_SECONDS}s; evidence in ${PROOF_DIR}"
  fi
  sleep "${POLL_SECONDS}"
done

kctl -n "${NS}" logs "deploy/${OBJ_NAME}" --tail=200 > "${PROOF_DIR}/receiver.log" 2>&1 || true
echo "PASS: Prometheus reports ${ALERT_NAME} firing with product=${PRODUCT_LABEL}"
echo "PASS: Alertmanager lists ${ALERT_NAME} active on receiver ${AM_RECEIVER}"
echo "PASS: product webhook received firing ${ALERT_NAME} (product=${PRODUCT_LABEL}) from ${AM_RECEIVER}"
echo "PASS: product alert delivered rule -> Prometheus -> Alertmanager -> product webhook (evidence: ${PROOF_DIR})"

