#!/usr/bin/env bash
# NGINX Gateway Fabric LIVE probe (L3).
# Proves, through the NGF data plane:
#   1. Gateway API CRDs exist at the bundle version NGF 2.9.2 requires (v1.7.0).
#      Missing or wrong CRDs FAIL; they never SKIP.
#   2. GatewayClass nginx is Accepted and owned by the NGF controller.
#   3. The product Gateway is Programmed and its HTTPRoute is Accepted and
#      ResolvedRefs by the NGF controller.
#   4. NGF provisioned a data-plane Service for the Gateway that carries the
#      Gateway's spec.infrastructure labels.
#   5. A request for the route host/path returns the product's exact status and
#      body, including the X-Routed-By value the HTTPRoute filter injects.
#   6. A request with a non-matching Host returns 404 without the product body.
# Oracle values match chart-test/fixtures/gateway-api/nginx-gateway-fabric-product-values.yaml.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, ARTIFACTS_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
GATEWAY_CLASS="nginx"
NGF_CONTROLLER="gateway.nginx.org/nginx-gateway-controller"
GATEWAY_API_BUNDLE="v1.7.0"
ROUTE_HOST="catalog.ngf.example.test"
ROUTE_PATH="/api"
EXPECTED_STATUS="200"
EXPECTED_BODY="catalog-api ngf-l3-proof routed-by=nginx-gateway-fabric"
INFRA_LABEL_KEY="app.kubernetes.io/part-of"
INFRA_LABEL_VALUE="catalog-api"
CURL_IMAGE="quay.io/curl/curl:8.20.0"
WAIT_ATTEMPTS="${NGF_PROBE_WAIT_ATTEMPTS:-40}"
WAIT_SLEEP="${NGF_PROBE_WAIT_SLEEP:-3}"
REQUEST_ATTEMPTS="${NGF_PROBE_REQUEST_ATTEMPTS:-10}"

if [ -z "${ARTIFACTS_DIR:-}" ] || [ ! -d "${ARTIFACTS_DIR}" ]; then
  echo "FAIL: ARTIFACTS_DIR must point to the current scenario's existing artifacts directory" >&2
  exit 1
fi
EVIDENCE_DIR="${ARTIFACTS_DIR}/nginx-gateway-fabric"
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

echo "==> [1] Gateway API CRDs at bundle-version ${GATEWAY_API_BUNDLE}"
for crd in gatewayclasses gateways httproutes; do
  name="${crd}.gateway.networking.k8s.io"
  if ! crd_json=$(kctl get crd "${name}" -o json 2>/dev/null); then
    fail "required Gateway API CRD ${name} is missing (NGF needs bundle ${GATEWAY_API_BUNDLE})"
  fi
  bundle=$(jq -r '.metadata.annotations["gateway.networking.k8s.io/bundle-version"] // ""' <<< "${crd_json}")
  channel=$(jq -r '.metadata.annotations["gateway.networking.k8s.io/channel"] // ""' <<< "${crd_json}")
  if [ "${bundle}" != "${GATEWAY_API_BUNDLE}" ]; then
    fail "CRD ${name} has bundle-version '${bundle}', NGF 2.9.2 requires ${GATEWAY_API_BUNDLE}"
  fi
  echo "PASS: CRD ${name} bundle-version=${bundle} channel=${channel}"
done

echo "==> [2] GatewayClass ${GATEWAY_CLASS} Accepted by ${NGF_CONTROLLER}"
gc_accepted=""
for ((i = 1; i <= WAIT_ATTEMPTS; i++)); do
  gc_json=$(kctl get gatewayclass "${GATEWAY_CLASS}" -o json 2>/dev/null || echo "{}")
  gc_controller=$(jq -r '.spec.controllerName // ""' <<< "${gc_json}")
  gc_accepted=$(condition_status "${gc_json}" '.status.conditions' Accepted)
  [ "${gc_controller}" = "${NGF_CONTROLLER}" ] && [ "${gc_accepted}" = "True" ] && break
  sleep "${WAIT_SLEEP}"
done
printf '%s\n' "${gc_json}" > "${EVIDENCE_DIR}/gatewayclass.json"
[ "${gc_controller}" = "${NGF_CONTROLLER}" ] || \
  fail "GatewayClass ${GATEWAY_CLASS} controllerName is '${gc_controller}', expected ${NGF_CONTROLLER}"
[ "${gc_accepted}" = "True" ] || fail "GatewayClass ${GATEWAY_CLASS} Accepted='${gc_accepted}'"
echo "PASS: GatewayClass ${GATEWAY_CLASS} Accepted=True controller=${gc_controller}"

echo "==> [3] Product HTTPRoute and Gateway programmed by NGF"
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
for ((i = 1; i <= WAIT_ATTEMPTS; i++)); do
  gw_json=$(kctl -n "${NS}" get gateway "${GW_NAME}" -o json 2>/dev/null || echo "{}")
  gw_programmed=$(condition_status "${gw_json}" '.status.conditions' Programmed)
  listener_programmed=$(jq -r '[.status.listeners[]?.conditions[]? | select(.type == "Programmed") | .status] |
    if length > 0 and all(. == "True") then "True" else "False" end' <<< "${gw_json}")
  [ "${gw_programmed}" = "True" ] && [ "${listener_programmed}" = "True" ] && break
  sleep "${WAIT_SLEEP}"
done
printf '%s\n' "${gw_json}" > "${EVIDENCE_DIR}/gateway.json"
gw_class=$(jq -r '.spec.gatewayClassName // ""' <<< "${gw_json}")
[ "${gw_class}" = "${GATEWAY_CLASS}" ] || fail "Gateway ${GW_NAME} gatewayClassName='${gw_class}', expected ${GATEWAY_CLASS}"
[ "${gw_programmed}" = "True" ] || fail "Gateway ${GW_NAME} Programmed='${gw_programmed}'"
[ "${listener_programmed}" = "True" ] || fail "Gateway ${GW_NAME} listeners are not all Programmed=True"
echo "PASS: Gateway ${GW_NAME} class=${gw_class} Programmed=True, listeners Programmed=True"

# jq variables, not shell expansions.
# shellcheck disable=SC2016
parent_filter='[.status.parents[]? | select(.controllerName == $c and .parentRef.name == $g)][0] // {}'
route_accepted=""
route_resolved=""
for ((i = 1; i <= WAIT_ATTEMPTS; i++)); do
  r_json=$(kctl -n "${NS}" get httproute "${ROUTE_NAME}" -o json 2>/dev/null || echo "{}")
  parent=$(jq -c --arg c "${NGF_CONTROLLER}" --arg g "${GW_NAME}" "${parent_filter}" <<< "${r_json}")
  route_accepted=$(condition_status "${parent}" '.conditions' Accepted)
  route_resolved=$(condition_status "${parent}" '.conditions' ResolvedRefs)
  [ "${route_accepted}" = "True" ] && [ "${route_resolved}" = "True" ] && break
  sleep "${WAIT_SLEEP}"
done
printf '%s\n' "${r_json}" > "${EVIDENCE_DIR}/httproute.json"
[ "${route_accepted}" = "True" ] || fail "HTTPRoute ${ROUTE_NAME} Accepted='${route_accepted}' from ${NGF_CONTROLLER}"
[ "${route_resolved}" = "True" ] || fail "HTTPRoute ${ROUTE_NAME} ResolvedRefs='${route_resolved}' from ${NGF_CONTROLLER}"
echo "PASS: HTTPRoute ${ROUTE_NAME} Accepted=True ResolvedRefs=True by ${NGF_CONTROLLER}"

echo "==> [4] NGF data-plane Service for Gateway ${GW_NAME}"
svc_json=$(kctl -n "${NS}" get service -l "gateway.networking.k8s.io/gateway-name=${GW_NAME}" -o json 2>/dev/null) || \
  fail "could not list data-plane Services for Gateway ${GW_NAME}"
printf '%s\n' "${svc_json}" > "${EVIDENCE_DIR}/data-plane-service.json"
svc_count=$(jq -r '.items | length' <<< "${svc_json}")
[ "${svc_count}" = "1" ] || fail "expected exactly 1 NGF data-plane Service for Gateway ${GW_NAME}, found ${svc_count}"
SVC_NAME=$(jq -r '.items[0].metadata.name' <<< "${svc_json}")
SVC_IP=$(jq -r '.items[0].spec.clusterIP // ""' <<< "${svc_json}")
svc_label=$(jq -r --arg k "${INFRA_LABEL_KEY}" '.items[0].metadata.labels[$k] // ""' <<< "${svc_json}")
svc_port=$(jq -r '[.items[0].spec.ports[]? | select(.port == 80)] | length' <<< "${svc_json}")
[[ "${SVC_IP}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "data-plane Service ${SVC_NAME} has no IPv4 ClusterIP ('${SVC_IP}')"
[ "${svc_port}" = "1" ] || fail "data-plane Service ${SVC_NAME} does not expose port 80"
[ "${svc_label}" = "${INFRA_LABEL_VALUE}" ] || \
  fail "data-plane Service ${SVC_NAME} label ${INFRA_LABEL_KEY}='${svc_label}', expected ${INFRA_LABEL_VALUE} from Gateway infrastructure"
echo "PASS: NGF data-plane Service ${SVC_NAME} ${SVC_IP}:80 carries ${INFRA_LABEL_KEY}=${INFRA_LABEL_VALUE}"

# http_probe <label> <host> -> sets PROBE_STATUS and PROBE_BODY. Runs one
# uniquely named curl pod against the data-plane ClusterIP and reads its log.
http_probe() {
  local label="$1" host="$2" pod phase log ok=0
  pod="ngf-probe-${RUN_SUFFIX}-${label}-${PROBE_SEQ}"
  PROBE_SEQ=$((PROBE_SEQ + 1))
  CREATED_PODS+=("${pod}")
  kctl -n "${NS}" run "${pod}" --image="${CURL_IMAGE}" --restart=Never \
    --labels="helm-testgrid-matrix/probe=ngf-${RUN_SUFFIX}" --command -- \
    curl -sS --max-time 10 -H "Host: ${host}" -w '\nHTTP_STATUS:%{http_code}\n' \
    "http://${SVC_IP}:80${ROUTE_PATH}/items" >/dev/null || return 1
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

echo "==> [5] Matching host ${ROUTE_HOST}${ROUTE_PATH} through NGF returns ${EXPECTED_STATUS} + exact product body"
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
echo "PASS: HTTP ${PROBE_STATUS} body='${PROBE_BODY}' via NGF data plane ${SVC_NAME}"

NOMATCH_HOST="nomatch-${RUN_SUFFIX}.ngf.example.test"
echo "==> [6] Non-matching host ${NOMATCH_HOST} returns 404"
PROBE_STATUS=""
PROBE_BODY=""
http_probe nomatch "${NOMATCH_HOST}" || fail "non-matching host probe pod did not complete successfully"
[ "${PROBE_STATUS}" = "404" ] || fail "non-matching host returned status '${PROBE_STATUS:-none}', expected 404"
case "${PROBE_BODY}" in
  *"${EXPECTED_BODY}"*) fail "non-matching host response contains the product body" ;;
esac
echo "PASS: non-matching host returned 404 without the product body"

echo "PASS: NGINX Gateway Fabric routed ${ROUTE_HOST}${ROUTE_PATH} to ${RELEASE} and rejected other hosts (evidence: ${EVIDENCE_DIR})"
