#!/usr/bin/env bash
# F5 NGINX Ingress Controller (nginx.org) LIVE smoke assertion.
#
# Proves through the controller's data plane:
#   1. IngressClass "nginx" is served by nginx.org/ingress-controller and the
#      controller accepted the product Ingress (AddedOrUpdated event).
#   2. Routing: product Host + /shop/<token> returns HTTP 200 and the exact
#      upstream body.
#   3. nginx.org/rewrites effect: the upstream sees /<token> (prefix stripped),
#      while a probe-owned control Ingress without the annotation, on the same
#      Service and path, sees /shop/<token>.
#   4. Host isolation: an unknown Host returns 404 from the controller.
#
# Creates only a uniquely named client Pod and control Ingress, deletes both by
# exact name on exit. Evidence goes to ARTIFACTS_DIR/f5-nginx-ingress/.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, ARTIFACTS_DIR
set -euo pipefail

NS="${NAMESPACE:-storefront}"
RELEASE="${RELEASE:-storefront}"
CTRL_NS="${F5_NIC_NAMESPACE:-nginx-ingress}"
CTRL_RELEASE="${F5_NIC_RELEASE:-nginx-ingress}"
CTRL_SVC="${CTRL_RELEASE}-controller"
CLASS="nginx"
EXPECTED_CONTROLLER="nginx.org/ingress-controller"
CURL_IMAGE="quay.io/curl/curl:8.20.0"
ATTEMPTS="${F5_NIC_ATTEMPTS:-24}"
SLEEP_SECONDS="${F5_NIC_SLEEP_SECONDS:-5}"

if [ -z "${ARTIFACTS_DIR:-}" ] || [ ! -d "${ARTIFACTS_DIR}" ]; then
  echo "FAIL: ARTIFACTS_DIR must point to the current scenario's existing artifacts directory" >&2
  exit 1
fi
EVIDENCE_DIR="${ARTIFACTS_DIR}/f5-nginx-ingress"
mkdir -p "${EVIDENCE_DIR}"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

SUFFIX=$(openssl rand -hex 4)
[[ "${SUFFIX}" =~ ^[0-9a-f]{8}$ ]] || fail "could not generate a probe suffix"
CLIENT_POD="f5nic-client-${SUFFIX}"
CONTROL_INGRESS="f5nic-control-${SUFFIX}"
CONTROL_HOST="control-${SUFFIX}.f5nic.test"
UNKNOWN_HOST="unknown-${SUFFIX}.f5nic.test"
TOKEN="f5nic-${SUFFIX}"
CLIENT_CREATED=false
CONTROL_CREATED=false

cleanup() {
  if [ "${CONTROL_CREATED}" = "true" ]; then
    kctl -n "${NS}" delete ingress "${CONTROL_INGRESS}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
  if [ "${CLIENT_CREATED}" = "true" ]; then
    kctl -n "${NS}" delete pod "${CLIENT_POD}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
}
trap 'cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "==> Verifying IngressClass ${CLASS} belongs to ${EXPECTED_CONTROLLER}"
CLASS_CONTROLLER=$(kctl get ingressclass "${CLASS}" -o jsonpath='{.spec.controller}' 2>/dev/null || true)
[ "${CLASS_CONTROLLER}" = "${EXPECTED_CONTROLLER}" ] || \
  fail "IngressClass ${CLASS} controller is '${CLASS_CONTROLLER:-missing}', expected ${EXPECTED_CONTROLLER}"
echo "PASS: IngressClass ${CLASS} -> ${CLASS_CONTROLLER}"

echo "==> Waiting for F5 NGINX Ingress Controller pods Ready"
kctl -n "${CTRL_NS}" wait pod -l "app.kubernetes.io/instance=${CTRL_RELEASE}" \
  --for=condition=Ready --timeout=3m >/dev/null || fail "controller pods in ${CTRL_NS} not Ready"
CTRL_IMAGE=$(kctl -n "${CTRL_NS}" get deploy "${CTRL_SVC}" \
  -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
case "${CTRL_IMAGE}" in
  nginx/nginx-ingress:*|*/nginx/nginx-ingress:*) echo "PASS: controller image ${CTRL_IMAGE}" ;;
  *) fail "controller deployment ${CTRL_NS}/${CTRL_SVC} image is '${CTRL_IMAGE:-missing}', not nginx/nginx-ingress" ;;
esac

echo "==> Reading product Ingress ${NS}/${RELEASE}"
ING_JSON=$(kctl -n "${NS}" get ingress "${RELEASE}" -o json 2>/dev/null) || fail "product Ingress ${NS}/${RELEASE} not found"
printf '%s\n' "${ING_JSON}" > "${EVIDENCE_DIR}/product-ingress.json"
ING_CLASS=$(jq -r '.spec.ingressClassName // empty' <<< "${ING_JSON}")
HOST=$(jq -r '.spec.rules[0].host // empty' <<< "${ING_JSON}")
ING_PATH=$(jq -r '.spec.rules[0].http.paths[0].path // empty' <<< "${ING_JSON}")
BACKEND_SVC=$(jq -r '.spec.rules[0].http.paths[0].backend.service.name // empty' <<< "${ING_JSON}")
BACKEND_PORT=$(jq -c '.spec.rules[0].http.paths[0].backend.service.port // {}' <<< "${ING_JSON}")
REWRITES=$(jq -r '.metadata.annotations["nginx.org/rewrites"] // empty' <<< "${ING_JSON}")
[ "${ING_CLASS}" = "${CLASS}" ] || fail "product Ingress ingressClassName is '${ING_CLASS:-unset}', expected ${CLASS}"
[ -n "${HOST}" ] || fail "product Ingress has no host"
[ "${ING_PATH}" = "/shop/" ] || fail "product Ingress path is '${ING_PATH:-unset}', expected /shop/"
[ "${REWRITES}" = "serviceName=${BACKEND_SVC} rewrite=/" ] || \
  fail "nginx.org/rewrites is '${REWRITES:-unset}', expected 'serviceName=${BACKEND_SVC} rewrite=/'"
echo "PASS: Ingress class=${ING_CLASS} host=${HOST} path=${ING_PATH} nginx.org/rewrites='${REWRITES}'"

# Wait for the controller to emit a Normal AddedOrUpdated event for an Ingress.
wait_accepted() {
  local name="$1" reason="" i
  for ((i = 1; i <= ATTEMPTS; i++)); do
    reason=$(kctl -n "${NS}" get events \
      --field-selector "involvedObject.kind=Ingress,involvedObject.name=${name},reason=AddedOrUpdated" \
      -o jsonpath='{.items[*].reason}' 2>/dev/null || true)
    if [[ " ${reason} " == *" AddedOrUpdated "* ]]; then
      return 0
    fi
    sleep "${SLEEP_SECONDS}"
  done
  return 1
}

echo "==> Waiting for controller to accept the product Ingress"
wait_accepted "${RELEASE}" || fail "no AddedOrUpdated event from the controller for Ingress ${NS}/${RELEASE}"
echo "PASS: controller reported AddedOrUpdated for ${NS}/${RELEASE}"

echo "==> Creating control Ingress ${CONTROL_INGRESS} (same Service and path, no annotations)"
CONTROL_CREATED=true
kctl -n "${NS}" apply -f - >/dev/null <<EOF || fail "could not create control Ingress ${CONTROL_INGRESS}"
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: ${CONTROL_INGRESS}
  labels:
    helm-testgrid-matrix/probe: f5-nginx-ingress
spec:
  ingressClassName: ${CLASS}
  rules:
    - host: ${CONTROL_HOST}
      http:
        paths:
          - path: ${ING_PATH}
            pathType: Prefix
            backend:
              service:
                name: ${BACKEND_SVC}
                port: ${BACKEND_PORT}
EOF
wait_accepted "${CONTROL_INGRESS}" || fail "no AddedOrUpdated event for control Ingress ${CONTROL_INGRESS}"
echo "PASS: controller accepted control Ingress ${CONTROL_INGRESS}"

echo "==> Starting client pod ${CLIENT_POD}"
CLIENT_CREATED=true
kctl -n "${NS}" run "${CLIENT_POD}" --restart=Never --image="${CURL_IMAGE}" \
  --labels="helm-testgrid-matrix/probe=f5-nginx-ingress" \
  --command -- sleep 600 >/dev/null || fail "could not create client pod ${CLIENT_POD}"
kctl -n "${NS}" wait pod "${CLIENT_POD}" --for=condition=Ready --timeout=3m >/dev/null || \
  fail "client pod ${CLIENT_POD} not Ready"

CTRL_URL="http://${CTRL_SVC}.${CTRL_NS}.svc.cluster.local"

# probe <label> <host> <path> <expected status> <expected body|-> ; retries until match.
probe() {
  local label="$1" host="$2" path="$3" want_code="$4" want_body="$5"
  local out code body i
  for ((i = 1; i <= ATTEMPTS; i++)); do
    out=$(kctl -n "${NS}" exec "${CLIENT_POD}" -- \
      curl -sS --max-time 10 -w '\n%{http_code}' -H "Host: ${host}" "${CTRL_URL}${path}" 2>/dev/null) || out=$'\n000'
    code="${out##*$'\n'}"
    body="${out%$'\n'*}"
    body="${body%$'\n'}"
    if [ "${code}" = "${want_code}" ] && { [ "${want_body}" = "-" ] || [ "${body}" = "${want_body}" ]; }; then
      printf 'host=%s path=%s status=%s\n%s\n' "${host}" "${path}" "${code}" "${body}" > "${EVIDENCE_DIR}/${label}.txt"
      echo "PASS: ${label}: Host ${host} GET ${path} -> ${code} '${body:0:80}'"
      return 0
    fi
    sleep "${SLEEP_SECONDS}"
  done
  printf 'host=%s path=%s status=%s\n%s\n' "${host}" "${path}" "${code}" "${body}" > "${EVIDENCE_DIR}/${label}.txt"
  fail "${label}: Host ${host} GET ${path} -> ${code} '${body:0:120}', expected ${want_code} body '${want_body}' (- = any)"
}

echo "==> Routing + nginx.org/rewrites through ${CTRL_URL}"
probe routed-rewritten "${HOST}" "/shop/${TOKEN}" 200 "storefront uri=/${TOKEN}"
probe control-unrewritten "${CONTROL_HOST}" "/shop/${TOKEN}" 200 "storefront uri=/shop/${TOKEN}"
probe unknown-host "${UNKNOWN_HOST}" "/shop/${TOKEN}" 404 "-"

kctl -n "${CTRL_NS}" get deploy "${CTRL_SVC}" -o json 2>/dev/null | \
  jq '{controllerImage: .spec.template.spec.containers[0].image, chart: .metadata.labels["helm.sh/chart"]}' \
  > "${EVIDENCE_DIR}/versions.json" 2>/dev/null || true

echo "PASS: F5 NGINX Ingress Controller routes ${HOST}${ING_PATH} and honors nginx.org/rewrites"
