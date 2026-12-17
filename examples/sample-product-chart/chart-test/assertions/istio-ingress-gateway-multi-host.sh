#!/usr/bin/env bash
# Istio ingress gateway multi-host smoke assertion.
# Verifies: multi-host Gateway with two server blocks, VirtualService
# routes each host to its own backend (skywatcher vs scope) and that each
# backend answers with its own marker, not only HTTP 200.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"

SW_HOST="skywatcher.${RELEASE}.test.local"
API_HOST="api.${RELEASE}.test.local"
SW_MARKER="backend=skywatcher"
API_MARKER="backend=scope"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

echo "==> Creating multi-host Istio Gateway + VirtualService"
# 2>&1: the Istio webhook reports a shadowed rule as an apply warning.
APPLY_OUT=$(kctl -n "${NS}" apply -f - 2>&1 <<EOF
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata:
  name: ${RELEASE}-igw-multi
  namespace: ${NS}
spec:
  selector:
    istio: ingressgateway
  servers:
    - port:
        number: 80
        name: http-skywatcher
        protocol: HTTP
      hosts:
        - "${SW_HOST}"
    - port:
        number: 80
        name: http-api
        protocol: HTTP
      hosts:
        - "${API_HOST}"
---
apiVersion: networking.istio.io/v1beta1
kind: VirtualService
metadata:
  name: ${RELEASE}-vs-multi
  namespace: ${NS}
spec:
  hosts:
    - "${SW_HOST}"
    - "${API_HOST}"
  gateways:
    - ${RELEASE}-igw-multi
  http:
    - match:
        - authority:
            exact: "${SW_HOST}"
      route:
        - destination:
            host: "${RELEASE}.${NS}.svc.cluster.local"
            port:
              number: 80
    - match:
        - authority:
            exact: "${API_HOST}"
      route:
        - destination:
            host: "${RELEASE}-scope.${NS}.svc.cluster.local"
            port:
              number: 80
EOF
) || { echo "${APPLY_OUT}" >&2; echo "FAIL: kubectl apply of Gateway + VirtualService failed" >&2; exit 1; }
echo "${APPLY_OUT}"
if echo "${APPLY_OUT}" | grep -qi "not used"; then
  echo "FAIL: Istio reports a VirtualService rule that no request can reach" >&2
  exit 1
fi

echo "==> Waiting for istiod to reconcile Gateway + VirtualService (15s)"
sleep 15

echo "==> Verifying Gateway resource is admitted"
if kctl -n "${NS}" get gateway "${RELEASE}-igw-multi" > /dev/null 2>&1; then
  echo "  ✓ Gateway ${RELEASE}-igw-multi exists"
else
  echo "FAIL: Gateway ${RELEASE}-igw-multi not found" >&2
  exit 1
fi

echo "==> Getting istio-ingressgateway pod IP"
GW_POD_IP=$(kctl -n istio-system get pod \
  -l app=istio-ingressgateway \
  -o jsonpath='{.items[0].status.podIP}' 2>/dev/null || echo "")
if [ -z "${GW_POD_IP}" ]; then
  echo "FAIL: Could not find istio-ingressgateway pod" >&2
  exit 1
fi
echo "  Gateway pod IP: ${GW_POD_IP}"

echo "==> Writing a distinct marker page into each backend"
if ! kctl -n "${NS}" exec "deploy/${RELEASE}" -c app -- sh -c \
  "printf '%s' '${SW_MARKER}' > /usr/share/nginx/html/index.html"; then
  echo "FAIL: cannot write the marker page into deploy/${RELEASE}" >&2
  exit 1
fi
if ! kctl -n "${NS}" exec "deploy/${RELEASE}-scope" -c scope -- sh -c \
  "printf '%s' '${API_MARKER}' > /usr/share/nginx/html/index.html"; then
  echo "FAIL: cannot write the marker page into deploy/${RELEASE}-scope" >&2
  exit 1
fi

# probe <pod name> <host>: sets PROBE_CODE and PROBE_BODY.
probe() {
  local out
  out=$(kctl -n "${NS}" run "$1" --restart=Never --rm -i \
    --image=quay.io/curl/curl:8.20.0 --timeout=60s \
    -- sh -c "curl -s --max-time 20 -w '\nHTTP_CODE=%{http_code}\n' \
      -H 'Host: $2' 'http://${GW_POD_IP}:80/'" 2>/dev/null || echo "HTTP_CODE=000")
  PROBE_CODE=$(echo "${out}" | grep -oE 'HTTP_CODE=[0-9]{3}' | tail -1 | cut -d= -f2 || true)
  PROBE_CODE="${PROBE_CODE:-000}"
  PROBE_BODY=$(echo "${out}" | grep -v 'HTTP_CODE=' || true)
}

echo "==> Probing skywatcher host through gateway"
probe ct-igw-sw "${SW_HOST}"
SW_CODE="${PROBE_CODE}"
SW_BODY="${PROBE_BODY}"
echo "  Skywatcher HTTP code: ${SW_CODE}"
echo "  Skywatcher body: ${SW_BODY}"

echo "==> Probing api host through gateway"
probe ct-igw-api "${API_HOST}"
API_CODE="${PROBE_CODE}"
API_BODY="${PROBE_BODY}"
echo "  API HTTP code: ${API_CODE}"
echo "  API body: ${API_BODY}"

FAILURES=0
if [ "${SW_CODE}" != "200" ]; then
  echo "FAIL: skywatcher host expected 200, got ${SW_CODE}" >&2
  FAILURES=1
fi
if [ "${API_CODE}" != "200" ]; then
  echo "FAIL: api host expected 200, got ${API_CODE}" >&2
  FAILURES=1
fi

if [[ "${SW_BODY}" != *"${SW_MARKER}"* ]]; then
  echo "FAIL: skywatcher host did not reach its own backend (expected ${SW_MARKER})" >&2
  FAILURES=1
fi
if [[ "${API_BODY}" != *"${API_MARKER}"* ]]; then
  echo "FAIL: api host did not reach its own backend (expected ${API_MARKER})" >&2
  FAILURES=1
fi

if [ "${FAILURES}" -eq 0 ]; then
  echo "PASS: multi-host routing through istio ingress gateway verified"
else
  exit 1
fi
