#!/usr/bin/env bash
# Cilium Gateway API LIVE probe (L3).
# Proves, through the Cilium Gateway data path:
#   1. The Gateway API CRDs exist at the bundle version Cilium 1.19 documents
#      (v1.4.1) and were created before the cilium-operator pod started. The
#      operator reads the CRDs once at start; later CRDs need an operator
#      restart. Missing or wrong CRDs FAIL; they never SKIP.
#   2. GatewayClass cilium is Accepted by io.cilium/gateway-controller and the
#      Cilium helm release owns it (the chart renders it only when the CRDs
#      exist at install time).
#   3. The product Gateway is Programmed with an address from Cilium LB-IPAM and
#      its HTTPRoute is Accepted and ResolvedRefs by the Cilium controller.
#   4. The Gateway Service is a LoadBalancer Service whose ingress IP is that
#      address.
#   5. An in-cluster request to the Gateway address for the route host/path
#      returns the product's exact status and body, including the X-Routed-By
#      value the HTTPRoute filter injects.
#   6. A request with a non-matching Host returns 404 without the product body.
# Oracle values match chart-test/fixtures/gateway-api/cilium-gateway-api-product-values.yaml.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, ARTIFACTS_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
GATEWAY_CLASS="cilium"
CILIUM_CONTROLLER="io.cilium/gateway-controller"
CILIUM_NS="kube-system"
GATEWAY_API_BUNDLE="v1.4.1"
ROUTE_HOST="catalog.cilium.example.test"
ROUTE_PATH="/api"
EXPECTED_STATUS="200"
EXPECTED_BODY="catalog-api cilium-l3-proof routed-by=cilium-gateway-api"
CURL_IMAGE="quay.io/curl/curl:8.20.0"
WAIT_ATTEMPTS="${CILIUM_GW_WAIT_ATTEMPTS:-60}"
WAIT_SLEEP="${CILIUM_GW_WAIT_SLEEP:-3}"
REQUEST_ATTEMPTS="${CILIUM_GW_REQUEST_ATTEMPTS:-15}"

if [ -z "${ARTIFACTS_DIR:-}" ] || [ ! -d "${ARTIFACTS_DIR}" ]; then
  echo "FAIL: ARTIFACTS_DIR must point to the current scenario's existing artifacts directory" >&2
  exit 1
fi
EVIDENCE_DIR="${ARTIFACTS_DIR}/cilium-gateway-api"
mkdir -p "${EVIDENCE_DIR}"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

RUN_SUFFIX="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
[[ "${RUN_SUFFIX}" =~ ^[0-9a-f]{8}$ ]] || fail "could not generate a unique probe suffix"
CREATED_PODS=()
cleanup() {
  local pod
  for pod in "${CREATED_PODS[@]}"; do
    kctl -n "${NS}" delete pod "${pod}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}
trap 'cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# condition_status <json> <jq path to conditions array> <type>
condition_status() {
  jq -r --arg t "$3" "[$2[]? | select(.type == \$t) | .status][0] // \"\"" <<< "$1"
}

echo "==> [1] Gateway API CRDs at bundle-version ${GATEWAY_API_BUNDLE}, created before cilium-operator started"
op_json=$(kctl -n "${CILIUM_NS}" get pod -l io.cilium/app=operator -o json 2>/dev/null) || \
  fail "could not list cilium-operator pods in ns/${CILIUM_NS}"
op_count=$(jq -r '.items | length' <<< "${op_json}")
[ "${op_count}" -ge 1 ] || fail "no cilium-operator pod found in ns/${CILIUM_NS}"
op_first_start=$(jq -r '[.items[].status.startTime // empty] | min // ""' <<< "${op_json}")
[ -n "${op_first_start}" ] || fail "cilium-operator pod has no startTime"
for crd in gatewayclasses gateways httproutes grpcroutes referencegrants; do
  name="${crd}.gateway.networking.k8s.io"
  if ! crd_json=$(kctl get crd "${name}" -o json 2>/dev/null); then
    fail "required Gateway API CRD ${name} is missing (Cilium needs bundle ${GATEWAY_API_BUNDLE})"
  fi
  bundle=$(jq -r '.metadata.annotations["gateway.networking.k8s.io/bundle-version"] // ""' <<< "${crd_json}")
  channel=$(jq -r '.metadata.annotations["gateway.networking.k8s.io/channel"] // ""' <<< "${crd_json}")
  created=$(jq -r '.metadata.creationTimestamp // ""' <<< "${crd_json}")
  if [ "${bundle}" != "${GATEWAY_API_BUNDLE}" ]; then
    fail "CRD ${name} has bundle-version '${bundle}', Cilium 1.19 documents ${GATEWAY_API_BUNDLE}"
  fi
  # ISO 8601 UTC strings of equal length sort like the times they name.
  if [[ -z "${created}" || "${created}" > "${op_first_start}" ]]; then
    fail "CRD ${name} was created at '${created}', after cilium-operator started at ${op_first_start}: Cilium would have skipped Gateway API"
  fi
  echo "PASS: CRD ${name} bundle-version=${bundle} channel=${channel} created=${created} (operator started ${op_first_start})"
done

echo "==> [2] GatewayClass ${GATEWAY_CLASS} Accepted by ${CILIUM_CONTROLLER}"
gc_accepted=""
for ((i = 1; i <= WAIT_ATTEMPTS; i++)); do
  gc_json=$(kctl get gatewayclass "${GATEWAY_CLASS}" -o json 2>/dev/null || echo "{}")
  gc_controller=$(jq -r '.spec.controllerName // ""' <<< "${gc_json}")
  gc_accepted=$(condition_status "${gc_json}" '.status.conditions' Accepted)
  [ "${gc_controller}" = "${CILIUM_CONTROLLER}" ] && [ "${gc_accepted}" = "True" ] && break
  sleep "${WAIT_SLEEP}"
done
printf '%s\n' "${gc_json}" > "${EVIDENCE_DIR}/gatewayclass.json"
[ "${gc_controller}" = "${CILIUM_CONTROLLER}" ] || \
  fail "GatewayClass ${GATEWAY_CLASS} controllerName is '${gc_controller}', expected ${CILIUM_CONTROLLER} (is gatewayAPI.enabled set?)"
[ "${gc_accepted}" = "True" ] || fail "GatewayClass ${GATEWAY_CLASS} Accepted='${gc_accepted}'"
gc_owner=$(jq -r '.metadata.annotations["meta.helm.sh/release-name"] // ""' <<< "${gc_json}")
[ "${gc_owner}" = "cilium" ] || \
  fail "GatewayClass ${GATEWAY_CLASS} is not owned by the cilium helm release ('${gc_owner}'): the CRDs did not exist when Cilium installed"
echo "PASS: GatewayClass ${GATEWAY_CLASS} Accepted=True controller=${gc_controller} owned by helm release ${gc_owner}"

echo "==> [3] Product Gateway Programmed with an address, HTTPRoute accepted by Cilium"
route_json=$(kctl -n "${NS}" get httproute -l "app.kubernetes.io/instance=${RELEASE}" -o json 2>/dev/null) || \
  fail "could not list HTTPRoutes for release ${RELEASE} in ns/${NS}"
route_count=$(jq -r '.items | length' <<< "${route_json}")
[ "${route_count}" = "1" ] || fail "expected exactly 1 HTTPRoute for release ${RELEASE}, found ${route_count}"
ROUTE_NAME=$(jq -r '.items[0].metadata.name' <<< "${route_json}")
GW_NAME=$(jq -r '.items[0].spec.parentRefs[0].name // ""' <<< "${route_json}")
route_hosts=$(jq -r '.items[0].spec.hostnames // [] | join(",")' <<< "${route_json}")
route_paths=$(jq -r '[.items[0].spec.rules[]?.matches[]?.path.value] | join(",")' <<< "${route_json}")
[ -n "${GW_NAME}" ] || fail "HTTPRoute ${ROUTE_NAME} has no Gateway parentRef"
[ "${route_hosts}" = "${ROUTE_HOST}" ] || \
  fail "HTTPRoute ${ROUTE_NAME} hostnames='${route_hosts}', expected ${ROUTE_HOST}"
[ "${route_paths}" = "${ROUTE_PATH}" ] || \
  fail "HTTPRoute ${ROUTE_NAME} paths='${route_paths}', expected ${ROUTE_PATH}"

gw_programmed=""
listener_programmed=""
GW_ADDR=""
for ((i = 1; i <= WAIT_ATTEMPTS; i++)); do
  gw_json=$(kctl -n "${NS}" get gateway "${GW_NAME}" -o json 2>/dev/null || echo "{}")
  gw_programmed=$(condition_status "${gw_json}" '.status.conditions' Programmed)
  listener_programmed=$(jq -r '[.status.listeners[]?.conditions[]? | select(.type == "Programmed") | .status] |
    if length > 0 and all(. == "True") then "True" else "False" end' <<< "${gw_json}")
  GW_ADDR=$(jq -r '[.status.addresses[]? | select(.type == "IPAddress") | .value][0] // ""' <<< "${gw_json}")
  [ "${gw_programmed}" = "True" ] && [ "${listener_programmed}" = "True" ] && [ -n "${GW_ADDR}" ] && break
  sleep "${WAIT_SLEEP}"
done
printf '%s\n' "${gw_json}" > "${EVIDENCE_DIR}/gateway.json"
gw_class=$(jq -r '.spec.gatewayClassName // ""' <<< "${gw_json}")
[ "${gw_class}" = "${GATEWAY_CLASS}" ] || fail "Gateway ${GW_NAME} gatewayClassName='${gw_class}', expected ${GATEWAY_CLASS}"
[ "${gw_programmed}" = "True" ] || fail "Gateway ${GW_NAME} Programmed='${gw_programmed}' (no LB-IPAM address?)"
[ "${listener_programmed}" = "True" ] || fail "Gateway ${GW_NAME} listeners are not all Programmed=True"
[[ "${GW_ADDR}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Gateway ${GW_NAME} has no IPv4 address in status ('${GW_ADDR}')"
echo "PASS: Gateway ${GW_NAME} class=${gw_class} Programmed=True address=${GW_ADDR}"

# jq variables, not shell expansions.
# shellcheck disable=SC2016
parent_filter='[.status.parents[]? | select(.controllerName == $c and .parentRef.name == $g)][0] // {}'
route_accepted=""
route_resolved=""
for ((i = 1; i <= WAIT_ATTEMPTS; i++)); do
  r_json=$(kctl -n "${NS}" get httproute "${ROUTE_NAME}" -o json 2>/dev/null || echo "{}")
  parent=$(jq -c --arg c "${CILIUM_CONTROLLER}" --arg g "${GW_NAME}" "${parent_filter}" <<< "${r_json}")
  route_accepted=$(condition_status "${parent}" '.conditions' Accepted)
  route_resolved=$(condition_status "${parent}" '.conditions' ResolvedRefs)
  [ "${route_accepted}" = "True" ] && [ "${route_resolved}" = "True" ] && break
  sleep "${WAIT_SLEEP}"
done
printf '%s\n' "${r_json}" > "${EVIDENCE_DIR}/httproute.json"
[ "${route_accepted}" = "True" ] || fail "HTTPRoute ${ROUTE_NAME} Accepted='${route_accepted}' from ${CILIUM_CONTROLLER}"
[ "${route_resolved}" = "True" ] || fail "HTTPRoute ${ROUTE_NAME} ResolvedRefs='${route_resolved}' from ${CILIUM_CONTROLLER}"
echo "PASS: HTTPRoute ${ROUTE_NAME} Accepted=True ResolvedRefs=True by ${CILIUM_CONTROLLER}"

echo "==> [4] Cilium Gateway Service for ${GW_NAME} carries ingress IP ${GW_ADDR}"
svc_json=$(kctl -n "${NS}" get service -l "gateway.networking.k8s.io/gateway-name=${GW_NAME}" -o json 2>/dev/null) || \
  fail "could not list Services for Gateway ${GW_NAME}"
printf '%s\n' "${svc_json}" > "${EVIDENCE_DIR}/gateway-service.json"
svc_count=$(jq -r '.items | length' <<< "${svc_json}")
[ "${svc_count}" = "1" ] || fail "expected exactly 1 Cilium Service for Gateway ${GW_NAME}, found ${svc_count}"
SVC_NAME=$(jq -r '.items[0].metadata.name' <<< "${svc_json}")
svc_type=$(jq -r '.items[0].spec.type // ""' <<< "${svc_json}")
svc_ingress=$(jq -r '[.items[0].status.loadBalancer.ingress[]?.ip] | join(",")' <<< "${svc_json}")
svc_port=$(jq -r '[.items[0].spec.ports[]? | select(.port == 80)] | length' <<< "${svc_json}")
[ "${svc_type}" = "LoadBalancer" ] || fail "Service ${SVC_NAME} type is '${svc_type}', expected LoadBalancer"
[ "${svc_ingress}" = "${GW_ADDR}" ] || fail "Service ${SVC_NAME} ingress IP '${svc_ingress}' != Gateway address ${GW_ADDR}"
[ "${svc_port}" = "1" ] || fail "Service ${SVC_NAME} does not expose port 80"
echo "PASS: Service ${SVC_NAME} type=LoadBalancer ingress=${svc_ingress} port 80"

# http_probe <label> <host> -> sets PROBE_STATUS and PROBE_BODY. Runs one
# uniquely named curl pod against the Gateway address and reads its log.
http_probe() {
  local label="$1" host="$2" pod phase log ok=0
  pod="cilium-gw-probe-${RUN_SUFFIX}-${label}-${PROBE_SEQ}"
  PROBE_SEQ=$((PROBE_SEQ + 1))
  CREATED_PODS+=("${pod}")
  kctl -n "${NS}" run "${pod}" --image="${CURL_IMAGE}" --restart=Never \
    --labels="helm-testgrid-matrix/probe=cilium-gw-${RUN_SUFFIX}" --command -- \
    curl -sS --max-time 10 -H "Host: ${host}" -w '\nHTTP_STATUS:%{http_code}\n' \
    "http://${GW_ADDR}:80${ROUTE_PATH}/items" >/dev/null || return 1
  for ((w = 1; w <= 60; w++)); do
    phase=$(kctl -n "${NS}" get pod "${pod}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [ "${phase}" = "Succeeded" ] || [ "${phase}" = "Failed" ]; then
      ok=1
      break
    fi
    sleep 2
  done
  [ "${ok}" = "1" ] || return 1
  log=$(kctl -n "${NS}" logs "${pod}" 2>/dev/null || echo "")
  kctl -n "${NS}" delete pod "${pod}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  PROBE_STATUS=$(printf '%s\n' "${log}" | sed -n 's/^HTTP_STATUS:\([0-9][0-9][0-9]\)$/\1/p' | tail -1)
  PROBE_BODY=$(printf '%s\n' "${log}" | sed '/^HTTP_STATUS:/d' | sed '/^$/d')
  printf 'host=%s path=%s%s status=%s\n%s\n' "${host}" "${ROUTE_PATH}" "/items" \
    "${PROBE_STATUS:-none}" "${PROBE_BODY}" > "${EVIDENCE_DIR}/response-${label}.txt"
  [ "${phase}" = "Succeeded" ]
}
PROBE_SEQ=1

echo "==> [5] Matching host ${ROUTE_HOST}${ROUTE_PATH} through Cilium returns ${EXPECTED_STATUS} + exact product body"
PROBE_STATUS=""
PROBE_BODY=""
for ((a = 1; a <= REQUEST_ATTEMPTS; a++)); do
  if http_probe match "${ROUTE_HOST}" && [ "${PROBE_STATUS}" = "${EXPECTED_STATUS}" ] && \
     [ "${PROBE_BODY}" = "${EXPECTED_BODY}" ]; then
    break
  fi
  echo "  attempt ${a}/${REQUEST_ATTEMPTS}: status='${PROBE_STATUS:-none}'"
  sleep "${WAIT_SLEEP}"
done
[ "${PROBE_STATUS}" = "${EXPECTED_STATUS}" ] || \
  fail "matching request returned status '${PROBE_STATUS:-none}', expected ${EXPECTED_STATUS}"
[ "${PROBE_BODY}" = "${EXPECTED_BODY}" ] || \
  fail "matching request body '${PROBE_BODY}' != expected '${EXPECTED_BODY}'"
echo "PASS: HTTP ${PROBE_STATUS} body='${PROBE_BODY}' via Cilium Gateway ${GW_ADDR}"

NOMATCH_HOST="nomatch-${RUN_SUFFIX}.cilium.example.test"
echo "==> [6] Non-matching host ${NOMATCH_HOST} returns 404"
PROBE_STATUS=""
PROBE_BODY=""
http_probe nomatch "${NOMATCH_HOST}" || fail "non-matching host probe pod did not complete successfully"
[ "${PROBE_STATUS}" = "404" ] || fail "non-matching host returned status '${PROBE_STATUS:-none}', expected 404"
case "${PROBE_BODY}" in
  *"${EXPECTED_BODY}"*) fail "non-matching host response contains the product body" ;;
esac
echo "PASS: non-matching host returned 404 without the product body"

echo "PASS: Cilium Gateway API routed ${ROUTE_HOST}${ROUTE_PATH} to ${RELEASE} and rejected other hosts (evidence: ${EVIDENCE_DIR})"
echo "ASSERTION_DEPTH: L3"
