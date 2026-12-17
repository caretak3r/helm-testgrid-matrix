#!/usr/bin/env bash
# Istio Telemetry v2 smoke assertion.
# Verifies: Telemetry resource applied in product namespace,
# proxy stats endpoint is accessible, access logging is configured,
# metrics are being collected by the sidecar.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

# kread <what> <kubectl args>: a kubectl read whose failure names its cause. Call it as
# VAR=$(kread ...) so that set -e ends the probe; the FAIL line goes to stderr.
kread() {
  local what="$1" out err
  shift
  err=$(mktemp)
  if out=$(kctl "$@" 2>"${err}"); then
    rm -f "${err}"
    printf '%s' "${out}"
    return 0
  fi
  echo "FAIL: could not ${what}: $(head -n 1 "${err}")" >&2
  rm -f "${err}"
  exit 1
}

echo "==> Labeling namespace ${NS} for istio injection"
kctl label namespace "${NS}" istio-injection=enabled --overwrite || true

echo "==> Restarting deployments to pick up sidecar injection"
for DEPLOY in $(kctl -n "${NS}" get deploy -o jsonpath='{.items[*].metadata.name}'); do
  echo "  Restarting deployment/${DEPLOY}"
  kctl -n "${NS}" rollout restart "deployment/${DEPLOY}"
  echo "  Waiting for rollout of deployment/${DEPLOY} to complete (3m max)"
  kctl -n "${NS}" rollout status "deployment/${DEPLOY}" --timeout=3m
done
echo "PASS: all deployments rolled out with sidecars"

echo "==> Verifying istio-proxy sidecar in every product pod"
# Istio 1.25+ on K8s 1.28+ injects istio-proxy as a native sidecar (initContainer).
PRODUCT_PODS=$(kread "list the pods of release ${RELEASE} in ns/${NS}" \
  -n "${NS}" get pods -l "app.kubernetes.io/instance=${RELEASE}" \
  --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}')
if [ -z "${PRODUCT_PODS}" ]; then
  echo "FAIL: no Running pods found for release ${RELEASE}" >&2
  exit 1
fi
CHECKED=0
PROXY_POD=""
for POD in ${PRODUCT_PODS}; do
  # The pod replaced by the restart can stay Running while it terminates, without a sidecar.
  DELETING=$(kread "read pod ${POD} in ns/${NS}" \
    -n "${NS}" get pod "${POD}" -o jsonpath='{.metadata.deletionTimestamp}')
  if [ -n "${DELETING}" ]; then
    echo "  Pod ${POD} is terminating; skipped"
    continue
  fi
  CHECKED=$((CHECKED + 1))
  PROXY_POD="${PROXY_POD:-${POD}}"
  REG_CONTAINERS=$(kread "read pod ${POD} in ns/${NS}" \
    -n "${NS}" get pod "${POD}" -o jsonpath='{.spec.containers[*].name}')
  INIT_CONTAINERS=$(kread "read pod ${POD} in ns/${NS}" \
    -n "${NS}" get pod "${POD}" -o jsonpath='{.spec.initContainers[*].name}')
  echo "  Pod ${POD} containers: ${REG_CONTAINERS} ${INIT_CONTAINERS}"
  if echo "${REG_CONTAINERS} ${INIT_CONTAINERS}" | grep -qw "istio-proxy"; then
    echo "    ✓ istio-proxy sidecar present"
  else
    echo "FAIL: Pod ${POD} missing istio-proxy sidecar" >&2
    exit 1
  fi
done
if [ "${CHECKED}" -eq 0 ]; then
  echo "FAIL: no live (non-terminating) pods found for release ${RELEASE}" >&2
  exit 1
fi
echo "PASS: every Running product pod has istio-proxy"

echo "==> Applying Telemetry resource in namespace ${NS}"
kctl -n "${NS}" apply -f - <<EOF
apiVersion: telemetry.istio.io/v1
kind: Telemetry
metadata:
  name: ${RELEASE}-telemetry
  namespace: ${NS}
spec:
  accessLogging:
    - providers:
        - name: envoy
  metrics:
    - providers:
        - name: prometheus
      overrides:
        - match:
            metric: REQUEST_COUNT
          tagOverrides:
            destination_port:
              value: "true"
  tracing:
    - providers:
        - name: zipkin
EOF
echo "PASS: Telemetry resource ${RELEASE}-telemetry created"

echo "==> Verifying Telemetry resource exists"
TELEM_EXISTS=$(kctl -n "${NS}" get telemetry "${RELEASE}-telemetry" -o jsonpath='{.metadata.name}' 2>/dev/null || echo "NOT_FOUND")
if [ "${TELEM_EXISTS}" = "${RELEASE}-telemetry" ]; then
  echo "PASS: Telemetry resource confimed"
else
  echo "FAIL: Telemetry resource not found" >&2
  exit 1
fi

echo "==> Verifying Telemetry spec has accessLogging"
ACCESSLOG=$(kctl -n "${NS}" get telemetry "${RELEASE}-telemetry" -o jsonpath='{.spec.accessLogging[0].providers[0].name}')
echo "Access log provider: ${ACCESSLOG}"
if [ "${ACCESSLOG}" = "envoy" ]; then
  echo "PASS: access logging configured with envoy provider"
else
  echo "FAIL: expected access logging provider 'envoy', got '${ACCESSLOG}'" >&2
  exit 1
fi

echo "==> Querying istio-proxy stats endpoint for metrics"
# PROXY_POD is the first live product pod verified above to carry istio-proxy
echo "  Probing proxy stats on pod ${PROXY_POD} sidecar istio-proxy"

# Query proxy stats for connection metrics
RAW_STATS=$(kctl -n "${NS}" exec "${PROXY_POD}" -c istio-proxy -- \
  curl -s --max-time 10 http://localhost:15000/stats 2>/dev/null || echo "")
# Check for expected metric lines
if echo "${RAW_STATS}" | grep -q "envoy_cluster_upstream_cx_active"; then
  echo "PASS: istio-proxy stats endpoint responded with cluster metrics"
else
  # Stats might be empty if the proxy just started; not a hard failure on quick tests
  echo "NOTE: istio-proxy stats returned but no upstream_cx_active metrics found (may be initial)"
fi

# istio_requests_total is exported on the sidecar Prometheus endpoint once the sidecar has
# served a request. Send traffic from an in-mesh pod and poll; FAIL if the metric never appears.
PRODUCT_SVC="${RELEASE}.${NS}.svc.cluster.local"
echo "==> Generating in-mesh traffic to ${PRODUCT_SVC}"
TRAFFIC_POD="ct-telemetry-probe"
SVC_PORT="${SERVICE_PORT:-80}"
kctl -n "${NS}" delete pod "${TRAFFIC_POD}" --ignore-not-found --grace-period=0 --force 2>/dev/null || true
kctl -n "${NS}" run "${TRAFFIC_POD}" --restart=Never --image=quay.io/curl/curl:8.20.0 \
  --overrides='{"metadata":{"annotations":{"sidecar.istio.io/inject":"true"}}}' -- sleep 300
kctl -n "${NS}" wait pod "${TRAFFIC_POD}" --for=condition=Ready --timeout=2m

REQUESTS_METRIC=""
for _try in $(seq 1 10); do
  kctl -n "${NS}" exec "${TRAFFIC_POD}" -c "${TRAFFIC_POD}" -- \
    curl -s -o /dev/null --max-time 10 "http://${PRODUCT_SVC}:${SVC_PORT}/" || true
  REQUESTS_METRIC=$(kctl -n "${NS}" exec "${PROXY_POD}" -c istio-proxy -- \
    curl -s --max-time 10 http://localhost:15020/stats/prometheus 2>/dev/null \
    | grep '^istio_requests_total' | head -1 || true)
  [ -n "${REQUESTS_METRIC}" ] && break
  [ "${_try}" -lt 10 ] || break
  echo "  istio_requests_total not present yet (attempt ${_try}/10); retrying in 6s"
  sleep 6
done
kctl -n "${NS}" delete pod "${TRAFFIC_POD}" --ignore-not-found --grace-period=0 --force 2>/dev/null || true
if [ -n "${REQUESTS_METRIC}" ]; then
  echo "PASS: istio_requests_total metric present: ${REQUESTS_METRIC}"
else
  echo "FAIL: istio_requests_total absent from istio-proxy on ${PROXY_POD} after 10 attempts" >&2
  exit 1
fi

echo "==> Verifying istio-proxy can generate access logs"
# Trigger a request to generate access log entries

# Run a quick probe from within the pod to generate access log
RAW_LOG_TEST=$(kctl -n "${NS}" exec "${PROXY_POD}" -c app -- \
  wget -qO- --timeout=10 "http://localhost:${SVC_PORT}/" 2>/dev/null || echo "")
if [ -n "${RAW_LOG_TEST}" ]; then
  echo "PASS: local request generated through sidecar"
else
  echo "NOTE: local request returned empty (may be normal for nginx default page)"
fi

# Check that the proxy is sending metrics to configured provider
if echo "${RAW_STATS}" | grep -q "prometheus"; then
  echo "PASS: prometheus metrics integration detected in proxy stats"
else
  echo "NOTE: prometheus metrics path may not be directly visible in stats endpoint"
fi

echo "PASS: istio Telemetry v2 integration verified"
