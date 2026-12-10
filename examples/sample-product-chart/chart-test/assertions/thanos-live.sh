#!/usr/bin/env bash
# Thanos LIVE query smoke assertion.
#
# Proves that a product series scraped by kube-prometheus-stack reaches Thanos
# Query through the Prometheus Thanos sidecar StoreAPI (no object storage):
#   1. The product ServiceMonitor exists and carries the kps release label.
#   2. Thanos Query /api/v1/stores lists >=1 sidecar StoreAPI endpoint.
#   3. Thanos Query /api/v1/query (dedup=true) for version{namespace=<ns>}
#      returns >=1 series with the product labels, the Prometheus external
#      label, and no prometheus_replica label (dedup applied).
#
# All HTTP calls go through the API server service proxy
# (kubectl get --raw), so the probe creates no cluster objects.
#
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR,
#           ARTIFACTS_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
THANOS_NS="${THANOS_NAMESPACE:-thanos}"
THANOS_QUERY_SVC="${THANOS_QUERY_SERVICE:-thanos-query}"
KPS_RELEASE="${KPS_RELEASE:-kps}"
EXPECTED_TIER="${EXPECTED_TIER:-backend}"
EXPECTED_TEAM="${EXPECTED_TEAM:-payments}"
EXPECTED_CLUSTER_LABEL="${EXPECTED_CLUSTER_LABEL:-helm-testgrid-matrix}"
ATTEMPTS="${THANOS_PROBE_ATTEMPTS:-60}"
INTERVAL="${THANOS_PROBE_INTERVAL:-5}"

if [ -z "${ARTIFACTS_DIR:-}" ] || [ ! -d "${ARTIFACTS_DIR}" ]; then
  echo "FAIL: ARTIFACTS_DIR must point to the current scenario's existing artifacts directory" >&2
  exit 1
fi
EVIDENCE_DIR="${ARTIFACTS_DIR}/thanos"
mkdir -p "${EVIDENCE_DIR}"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

PROXY="/api/v1/namespaces/${THANOS_NS}/services/http:${THANOS_QUERY_SVC}:http/proxy"

# ──────────────────────────────────────────────────────────────────
# 1. Product ServiceMonitor wired to the kps selector
# ──────────────────────────────────────────────────────────────────
echo "==> Checking ServiceMonitor for release ${RELEASE} in ${NS}"
SM_JSON=$(kctl -n "${NS}" get servicemonitors.monitoring.coreos.com \
  -l "app.kubernetes.io/instance=${RELEASE}" -o json 2>/dev/null || echo '{}')
SM_COUNT=$(printf '%s' "${SM_JSON}" | jq -r --arg rel "${KPS_RELEASE}" \
  '[.items[]? | select(.metadata.labels.release == $rel)] | length' 2>/dev/null || echo 0)
if [ "${SM_COUNT}" -lt 1 ]; then
  echo "FAIL: no ServiceMonitor for release ${RELEASE} in ${NS} labelled release=${KPS_RELEASE}" >&2
  exit 1
fi
printf '%s\n' "${SM_JSON}" > "${EVIDENCE_DIR}/servicemonitors.json"
echo "  ✓ ${SM_COUNT} ServiceMonitor(s) labelled release=${KPS_RELEASE}"

# ──────────────────────────────────────────────────────────────────
# 2. Thanos Query sees the Prometheus sidecar StoreAPI
# ──────────────────────────────────────────────────────────────────
echo "==> Waiting for Thanos Query to list a sidecar StoreAPI endpoint"
SIDECARS=0
STORES_JSON=""
for ((i = 1; i <= ATTEMPTS; i++)); do
  STORES_JSON=$(kctl get --raw "${PROXY}/api/v1/stores" 2>/dev/null || echo "")
  SIDECARS=$(printf '%s' "${STORES_JSON}" | jq -r \
    'if .status == "success" then [.data.sidecar[]? | select((.lastError // "") == "")] | length else 0 end' \
    2>/dev/null || echo 0)
  [ "${SIDECARS:-0}" -ge 1 ] && break
  sleep "${INTERVAL}"
done
printf '%s\n' "${STORES_JSON}" > "${EVIDENCE_DIR}/stores.json"
if [ "${SIDECARS:-0}" -lt 1 ]; then
  echo "FAIL: Thanos Query lists no healthy sidecar StoreAPI endpoint after ${ATTEMPTS} attempts" >&2
  exit 1
fi
echo "  ✓ ${SIDECARS} healthy sidecar StoreAPI endpoint(s)"

# ──────────────────────────────────────────────────────────────────
# 3. Product series through Thanos Query, deduplicated
# ──────────────────────────────────────────────────────────────────
PROMQL="version{namespace=\"${NS}\"}"
ENCODED=$(jq -rn --arg q "${PROMQL}" '$q | @uri')
echo "==> Querying Thanos Query: ${PROMQL} (dedup=true)"
MATCHED=0
QUERY_JSON=""
# shellcheck disable=SC2016  # single quotes intentional: $ns etc. are jq variables, not shell
JQ_MATCH='
  if .status == "success" and .data.resultType == "vector" then
    [.data.result[]? | .metric | select(
        .namespace == $ns
        and .product_example_com_tier == $tier
        and .product_example_com_team == $team
        and .cluster == $cluster
        and (has("prometheus_replica") | not))] | length
  else 0 end'
for ((i = 1; i <= ATTEMPTS; i++)); do
  QUERY_JSON=$(kctl get --raw "${PROXY}/api/v1/query?query=${ENCODED}&dedup=true" 2>/dev/null || echo "")
  MATCHED=$(printf '%s' "${QUERY_JSON}" | jq -r \
    --arg ns "${NS}" --arg tier "${EXPECTED_TIER}" --arg team "${EXPECTED_TEAM}" \
    --arg cluster "${EXPECTED_CLUSTER_LABEL}" "${JQ_MATCH}" 2>/dev/null || echo 0)
  [ "${MATCHED:-0}" -ge 1 ] && break
  sleep "${INTERVAL}"
done
printf '%s\n' "${QUERY_JSON}" > "${EVIDENCE_DIR}/query.json"
if [ "${MATCHED:-0}" -lt 1 ]; then
  echo "FAIL: Thanos Query returned no ${PROMQL} series with namespace=${NS}, product_example_com_tier=${EXPECTED_TIER}, product_example_com_team=${EXPECTED_TEAM}, cluster=${EXPECTED_CLUSTER_LABEL} and no prometheus_replica" >&2
  printf '%s' "${QUERY_JSON}" | jq -c '.data.result[]?.metric' 2>/dev/null | head -5 >&2 || true
  exit 1
fi
echo "  ✓ ${MATCHED} product series via Thanos Query:"
printf '%s' "${QUERY_JSON}" | jq -c '.data.result[].metric'

echo ""
echo "PASS: Thanos Query returns product series through the Prometheus sidecar StoreAPI"
echo "  evidence: ${EVIDENCE_DIR}/{servicemonitors,stores,query}.json"
