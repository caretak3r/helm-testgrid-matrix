#!/usr/bin/env bash
# DEPTH: L3
# Assert: gateway-routes-traffic — L3 behavioral assert that proves Gateway
# API route actually serves traffic through the data plane.
#
# This assert goes beyond mere Gateway/HTTPRoute object presence: it verifies
# the GatewayClass is Accepted, the Gateway listener is Programmed, the
# HTTPRoute is Accepted, and actual traffic through the gateway data-plane
# returns the expected HTTP status.
#
# PASS requires ALL of:
#   1. GatewayClass is Accepted=True.
#   2. Gateway listener is Programmed=True.
#   3. HTTPRoute is Accepted=True (or equivalent).
#   4. Probe through the gateway data-plane Service returns the expected HTTP status.
#
# FAIL paths:
#   - Gateway/HTTPRoute present but GatewayClass not Accepted.
#   - Gateway/HTTPRoute present but listener not Programmed.
#   - Gateway/HTTPRoute present but HTTPRoute not Accepted.
#   - Gateway/HTTPRoute present but traffic returns 503 or connection failure.
#   - Gateway API CRDs missing (or unreadable): the scenario asserts gateway
#     traffic, so a cluster without the CRDs is a broken setup, not an
#     inapplicable one. A SKIP here let a scenario that forgot the CRDs pass.
#
# Env-var parameterized (no hardcoded consumer names):
#   RELEASE, NAMESPACE, PROJECT_DIR, KUBE_CONTEXT, KUBECONFIG
#
# Scenario fields:
#   namespace            — required, product namespace
#   gateway_host         — optional, Host header value (default "${RELEASE}.${NAMESPACE}.svc")
#   gateway_class        — optional, GatewayClass name (default "envoy")
#   gateway_name         — optional, Gateway name (default "${RELEASE}-gw")
#   route_name           — optional, HTTPRoute name (default "${RELEASE}-route")
#   controller_namespace — optional, namespace of the gateway controller (default "envoy-gateway-system")
#   expected_status      — optional, expected HTTP status (default 200)
#   curl_image           — optional, curl image for probing
#   timeout              — optional, convergence budget and per-probe pod timeout (default "120s")
#   retries              — optional, retries after the initial probe (default 0)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

SCENARIO="$1"; IDX="$2"

NS=$(yq ".asserts[$IDX].namespace" "$SCENARIO")
RELEASE="${RELEASE:-$(yq '.product.release' "$SCENARIO")}"
GW_HOST=$(yq ".asserts[$IDX].gateway_host // \"${RELEASE}.${NS}.svc\"" "$SCENARIO")
GW_CLASS=$(yq ".asserts[$IDX].gateway_class // \"envoy\"" "$SCENARIO")
GW_NAME=$(yq ".asserts[$IDX].gateway_name // \"${RELEASE}-gw\"" "$SCENARIO")
ROUTE_NAME=$(yq ".asserts[$IDX].route_name // \"${RELEASE}-route\"" "$SCENARIO")
CTRL_NS=$(yq ".asserts[$IDX].controller_namespace // \"envoy-gateway-system\"" "$SCENARIO")
EXPECTED_STATUS=$(yq ".asserts[$IDX].expected_status // 200" "$SCENARIO")
CURL_IMAGE=$(yq ".asserts[$IDX].curl_image // \"quay.io/curl/curl:8.20.0\"" "$SCENARIO")
PTIMEOUT=$(yq ".asserts[$IDX].timeout // \"120s\"" "$SCENARIO")
RETRIES=$(yq ".asserts[$IDX].retries // 0" "$SCENARIO")
case "$RETRIES" in ''|*[!0-9]*) RETRIES=0 ;; esac
TIMEOUT_SECONDS=$(jq -nr --arg duration "$PTIMEOUT" '
  if $duration | test("^[0-9]+$") then $duration | tonumber
  elif $duration | test("^([0-9]+[hms])+$") then
    [$duration | scan("([0-9]+)([hms])")
      | (.[0] | tonumber) * ({"h":3600,"m":60,"s":1}[.[1]])] | add
  else error("timeout must use seconds, minutes, or hours") end
') || exit 1

kubectl_args=()
if [ -n "${KUBE_CONTEXT:-}" ]; then
  kubectl_args+=(--context "$KUBE_CONTEXT")
fi

kctl() { kubectl "${kubectl_args[@]}" "$@"; }

# ── Gateway API CRDs must exist ──────────────────────────────────────────
if ! kctl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  echo "FAIL: Gateway API CRD gateways.gateway.networking.k8s.io not found (or not readable); this scenario asserts gateway traffic, so install the CRDs in preinstall" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo 'ASSERTION_DETAIL: {"reason":"gateway_api_crds_missing","detail":"No gateways.gateway.networking.k8s.io CRD found"}'
  exit 1
fi

# ── Phase 1: Verify GatewayClass Accepted ────────────────────────────────
echo "==> Checking GatewayClass '${GW_CLASS}' Accepted"
GWCLASS_ACCEPTED=""
GWCLASS_ACCEPTED=$(kctl get gatewayclass "${GW_CLASS}" -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null || echo "")

if [ "${GWCLASS_ACCEPTED}" != "True" ]; then
  echo "FAIL: GatewayClass '${GW_CLASS}' is not Accepted (status: '${GWCLASS_ACCEPTED}')" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"gatewayclass_not_accepted\",\"detail\":\"GatewayClass '${GW_CLASS}' Accepted=${GWCLASS_ACCEPTED}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
fi
echo "PASS: GatewayClass '${GW_CLASS}' Accepted=True"

# ── Phase 2: Verify Gateway listener Programmed ──────────────────────────
echo ""
echo "==> Checking Gateway '${GW_NAME}' listener Programmed"
GW_PROGRAMMED=""
GW_PROGRAMMED=$(kctl -n "${NS}" get gateway "${GW_NAME}" -o jsonpath='{.status.listeners[0].conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo "False")

# Also try release-scoped gateway lookup
if [ -z "${GW_PROGRAMMED}" ] || [ "${GW_PROGRAMMED}" = "False" ]; then
  # The release manifest also finds a Gateway without the instance label. Only the
  # Gateway API group counts: an Istio Gateway (networking.istio.io) has the same kind.
  if ! GW_JSON=$(release_objects "$NS" "gateway" json); then
    echo "FAIL: live query failed: release_objects gateway -n $NS (cause above)" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  GW_LIST=$(printf '%s' "$GW_JSON" | jq -r --arg ns "$NS" '
    [.items[] | select((.apiVersion | startswith("gateway.networking.k8s.io/")) and .metadata.namespace == $ns)
     | .metadata.name][0] // ""')
  if [ -n "${GW_LIST}" ]; then
    GW_NAME="$GW_LIST"
    echo "Found release-scoped Gateway: ${GW_NAME}"
    GW_PROGRAMMED=$(kctl -n "${NS}" get gateway "${GW_NAME}" -o jsonpath='{.status.listeners[0].conditions[?(@.type=="Programmed")].status}' 2>/dev/null || echo "False")
  fi
fi

if [ "${GW_PROGRAMMED}" != "True" ]; then
  echo "FAIL: Gateway '${GW_NAME}' listener is not Programmed (status: '${GW_PROGRAMMED}')" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"gateway_not_programmed\",\"detail\":\"Gateway '${GW_NAME}' Programmed=${GW_PROGRAMMED}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
fi
echo "PASS: Gateway '${GW_NAME}' listener Programmed=True"

# ── Phase 3: Verify HTTPRoute Accepted ───────────────────────────────────
echo ""
echo "==> Checking HTTPRoute '${ROUTE_NAME}' Accepted"
ROUTE_ACCEPTED=""
ROUTE_ACCEPTED=$(kctl -n "${NS}" get httproute "${ROUTE_NAME}" -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status}' 2>/dev/null || echo "")

# Fallback: release-scoped HTTPRoute lookup
if [ -z "${ROUTE_ACCEPTED}" ]; then
  if ! ROUTE_JSON=$(release_objects "$NS" "httproute" json); then
    echo "FAIL: live query failed: release_objects httproute -n $NS (cause above)" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  ROUTE_LIST=$(printf '%s' "$ROUTE_JSON" | jq -r --arg ns "$NS" '
    [.items[] | select((.apiVersion | startswith("gateway.networking.k8s.io/")) and .metadata.namespace == $ns)
     | .metadata.name][0] // ""')
  if [ -n "${ROUTE_LIST}" ]; then
    ROUTE_NAME="$ROUTE_LIST"
    echo "Found release-scoped HTTPRoute: ${ROUTE_NAME}"
    ROUTE_ACCEPTED=$(kctl -n "${NS}" get httproute "${ROUTE_NAME}" -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status}' 2>/dev/null || echo "")
  fi
fi

if [ "${ROUTE_ACCEPTED}" != "True" ]; then
  echo "FAIL: HTTPRoute '${ROUTE_NAME}' is not Accepted (status: '${ROUTE_ACCEPTED}')" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"httproute_not_accepted\",\"detail\":\"HTTPRoute '${ROUTE_NAME}' Accepted=${ROUTE_ACCEPTED}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
fi
echo "PASS: HTTPRoute '${ROUTE_NAME}' Accepted=True"

# ── Phase 4: Find gateway data-plane Service ─────────────────────────────
echo ""
echo "==> Resolving gateway data-plane Service"

GW_SVC_NAME=""
GW_SVC_IP=""
GW_SVC_NS=""

# Service lookup order:
# 1. Product namespace (NS) via gateway.networking.k8s.io/gateway-name=<gw> label.
#    This catches Istio Gateway API, which auto-provisions the data-plane Service
#    in the same namespace as the Gateway resource.
# 2. Controller namespace (CTRL_NS) via Envoy-specific label.
# 3. Controller namespace (CTRL_NS) via istio.io/gateway-name label.
# 4. Controller namespace (CTRL_NS) via generic gateway.networking.k8s.io label.

# Step 1: Look in the product namespace first (e.g., Istio)
GW_SVC_NAME=$(kctl -n "${NS}" get svc -l "gateway.networking.k8s.io/gateway-name=${GW_NAME}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
if [ -n "${GW_SVC_NAME}" ]; then
  GW_SVC_NS="${NS}"
  echo "Found gateway Service in product namespace ${GW_SVC_NS}: ${GW_SVC_NAME}"
else
  # Step 2: Envoy Gateway label in controller namespace
  GW_SVC_NAME=$(kctl -n "${CTRL_NS}" get svc -l "gateway.envoyproxy.io/owning-gateway-name=${GW_NAME}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [ -n "${GW_SVC_NAME}" ]; then
    GW_SVC_NS="${CTRL_NS}"
    echo "Found gateway Service in controller namespace ${GW_SVC_NS} (Envoy): ${GW_SVC_NAME}"
  fi
fi

if [ -z "${GW_SVC_NAME}" ]; then
  # Step 3: Istio gateway label in controller namespace
  GW_SVC_NAME=$(kctl -n "${CTRL_NS}" get svc -l "istio.io/gateway-name=${GW_NAME}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [ -n "${GW_SVC_NAME}" ]; then
    GW_SVC_NS="${CTRL_NS}"
    echo "Found gateway Service in controller namespace ${GW_SVC_NS} (Istio label): ${GW_SVC_NAME}"
  fi
fi

if [ -z "${GW_SVC_NAME}" ]; then
  # Step 4: Generic label in controller namespace
  GW_SVC_NAME=$(kctl -n "${CTRL_NS}" get svc -l "gateway.networking.k8s.io/gateway-name=${GW_NAME}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [ -n "${GW_SVC_NAME}" ]; then
    GW_SVC_NS="${CTRL_NS}"
    echo "Found gateway Service in controller namespace ${GW_SVC_NS} (generic label): ${GW_SVC_NAME}"
  fi
fi

if [ -z "${GW_SVC_NAME}" ]; then
  echo "FAIL: could not find gateway data-plane Service for Gateway '${GW_NAME}' (checked product ns '${NS}' and controller ns '${CTRL_NS}')" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

GW_SVC_IP=$(kctl -n "${GW_SVC_NS}" get svc "${GW_SVC_NAME}" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
if [ -z "${GW_SVC_IP}" ]; then
  echo "FAIL: could not resolve ClusterIP for gateway Service '${GW_SVC_NAME}' in namespace ${GW_SVC_NS}" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

echo "Gateway Service: ${GW_SVC_NAME} (Namespace: ${GW_SVC_NS}, ClusterIP: ${GW_SVC_IP})"

# ── Phase 5: Probe through gateway data-plane ────────────────────────────
echo ""
echo "==> Probing through gateway with Host: ${GW_HOST}"

PROBE_ATTEMPT=0
PROBE_STARTED=$SECONDS
HTTP_CODE="000"

probe_gateway_settled() {
  PROBE_ATTEMPT=$((PROBE_ATTEMPT + 1))
  local probe_pod="ct-grt-$$-${PROBE_ATTEMPT}"
  local curl_raw=""

  # NOTE: Use `|| curl_raw="000"` NOT `|| echo "000"` inside $().
  # When curl fails (non-zero exit), kubectl exits non-zero and `|| echo "000"`
  # inside $() would APPEND "000" to the already-captured curl output, producing
  # e.g. "000000". The assignment form `|| var="val"` overwrites with the fallback.
  curl_raw=$(kctl -n "${NS}" run "${probe_pod}" --rm -i --restart=Never --quiet \
    --image="${CURL_IMAGE}" --pod-running-timeout="${PTIMEOUT}" -- \
    curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
      -H "Host: ${GW_HOST}" \
      "http://${GW_SVC_IP}:80/" 2>/dev/null) || curl_raw="000"

  # Extract last 3-digit HTTP status code.
  # kubectl run --rm -i may output the code twice ("200200") on some versions.
  # Using grep+tail to pick the last occurrence is robust against this.
  HTTP_CODE=$(printf '%s' "$curl_raw" | grep -oE '[0-9]{3}' | tail -1 || true)
  [ -n "$HTTP_CODE" ] || HTTP_CODE="000"

  echo "Gateway HTTP response (attempt ${PROBE_ATTEMPT}): ${HTTP_CODE}"
  [ "$HTTP_CODE" = "$EXPECTED_STATUS" ]
}

if ! probe_gateway_settled; then
  remaining=$((TIMEOUT_SECONDS - (SECONDS - PROBE_STARTED)))
  if [ "$RETRIES" -gt 0 ] && [ "$remaining" -gt 0 ]; then
    if ! wait_with_backoff "$((10#$RETRIES - 1))" "$remaining" -- probe_gateway_settled; then
      echo "Gateway did not serve ${EXPECTED_STATUS} within ${PTIMEOUT} (${PROBE_ATTEMPT} probe attempts)" >&2
    fi
  fi
fi

# ── Evaluate ─────────────────────────────────────────────────────────────
if [ "${HTTP_CODE}" = "${EXPECTED_STATUS}" ]; then
  echo "PASS: Gateway route served traffic successfully (HTTP ${HTTP_CODE})"
  echo "ASSERTION_RESULT: PASS"
  echo "{\"gateway\":\"${GW_NAME}\",\"route\":\"${ROUTE_NAME}\",\"host\":\"${GW_HOST}\",\"http_code\":\"${HTTP_CODE}\",\"namespace\":\"${NS}\",\"svc\":\"${GW_SVC_NAME}\",\"svc_namespace\":\"${GW_SVC_NS}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 0
elif [ "${HTTP_CODE}" = "503" ] || [ "${HTTP_CODE}" = "000" ] || [ "${HTTP_CODE}" = "028" ]; then
  echo "FAIL: Gateway/HTTPRoute present but traffic not served (HTTP ${HTTP_CODE})" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"traffic_not_served\",\"detail\":\"Gateway/HTTPRoute present but probe returned HTTP ${HTTP_CODE}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
else
  echo "FAIL: expected HTTP ${EXPECTED_STATUS}, got ${HTTP_CODE}" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"http_status_mismatch\",\"detail\":\"Expected ${EXPECTED_STATUS}, got ${HTTP_CODE}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
fi
