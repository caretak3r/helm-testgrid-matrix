#!/usr/bin/env bash
# Istio ambient mesh LIVE smoke assertion.
# Satisfies VAL-MSH-005 through VAL-MSH-008.
#
# Verifies:
#   VAL-MSH-005: ztunnel DaemonSet pods Ready in istio-system
#   VAL-MSH-006: namespace labeled istio.io/dataplane-mode=ambient;
#                target product pods are redirected without sidecars;
#                target pod IP and workload are present in ztunnel config
#   VAL-MSH-007: ambient probe gets 200 and a new target-bound ztunnel
#                connection metric reports mutual_tls
#   VAL-MSH-008: result status PASS; current-run artifacts include pod and
#                namespace manifests, ztunnel config, and before/after metrics
#
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, ARTIFACTS_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
SVC_PORT="${SERVICE_PORT:-80}"
PROBE_POD="ct-ambient-live-probe-$$"
PROBE_CREATED=false
PF_PID=""
KUBE_ARGS=()
if [ -n "${KUBE_CONTEXT:-}" ]; then
  KUBE_ARGS=(--context "$KUBE_CONTEXT")
fi

kctl() { kubectl "${KUBE_ARGS[@]}" "$@"; }

cleanup() {
  local status=$?
  if [ -n "$PF_PID" ]; then
    if kill -0 "$PF_PID" 2>/dev/null; then
      kill "$PF_PID" 2>/dev/null || true
    fi
    wait "$PF_PID" 2>/dev/null || true
    PF_PID=""
  fi
  if [ "$PROBE_CREATED" = "true" ]; then
    kctl -n "$NS" delete pod "$PROBE_POD" \
      --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  fi
  return "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ──────────────────────────────────────────────────────────────────
# VAL-MSH-005: ztunnel DaemonSet pods Ready
# ──────────────────────────────────────────────────────────────────
echo "==> VAL-MSH-005: Verifying ztunnel DaemonSet pods are Ready"
ZT_DS=$(kctl -n istio-system get daemonset ztunnel -o name 2>/dev/null || echo "")
if [ -n "$ZT_DS" ]; then
  echo "  ✓ ztunnel DaemonSet found: ${ZT_DS}"
else
  echo "FAIL: ztunnel DaemonSet not found in istio-system" >&2
  exit 1
fi

ZT_READY=$(kctl -n istio-system get pods -l app=ztunnel \
  -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
if echo "$ZT_READY" | grep -q "True"; then
  ZT_COUNT=$(echo "$ZT_READY" | grep -c "True" || echo "0")
  echo "  ✓ ${ZT_COUNT} ztunnel pod(s) Ready"
else
  echo "FAIL: ztunnel pods not Ready (got: ${ZT_READY})" >&2
  exit 1
fi

# Also check istiod is Ready (ambient profile still runs istiod)
ISTIOD_READY=$(kctl -n istio-system get pods -l app=istiod \
  -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
if echo "$ISTIOD_READY" | grep -q "True"; then
  echo "  ✓ istiod pods are Ready"
else
  echo "FAIL: istiod pods not Ready (got: ${ISTIOD_READY})" >&2
  exit 1
fi

# Check CNI pods (ambient requires CNI for traffic capture)
CNI_READY=$(kctl -n istio-system get pods -l k8s-app=istio-cni-node \
  -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
if echo "$CNI_READY" | grep -q "True"; then
  CNI_COUNT=$(echo "$CNI_READY" | grep -c "True" || echo "0")
  echo "  ✓ ${CNI_COUNT} CNI pod(s) Ready"
else
  echo "FAIL: CNI pods not found or not Ready (got: ${CNI_READY})" >&2
  exit 1
fi

# ──────────────────────────────────────────────────────────────────
# VAL-MSH-006: namespace label + no sidecar + ztunnel workload capture
# ──────────────────────────────────────────────────────────────────
echo "==> VAL-MSH-006: Verifying namespace ${NS} has istio.io/dataplane-mode=ambient label"
NS_LABEL=$(kctl get ns "$NS" \
  -o jsonpath='{.metadata.labels.istio\.io/dataplane-mode}' 2>/dev/null || echo "")
if [ "$NS_LABEL" = "ambient" ]; then
  echo "  ✓ Namespace ${NS} labeled istio.io/dataplane-mode=ambient"
else
  echo "FAIL: Namespace ${NS} label istio.io/dataplane-mode=${NS_LABEL} (expected: ambient)" >&2
  exit 1
fi

if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
  echo "FAIL: ambient proof requires the existing curl and jq host tools" >&2
  exit 1
fi

echo "==> VAL-MSH-006: Verifying target product pods are ambient-redirected without sidecars"
PRODUCT_PODS=$(kctl -n "$NS" get pods -l app.kubernetes.io/instance="$RELEASE" \
  --field-selector=status.phase=Running \
  -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || echo "")
if [ -z "$PRODUCT_PODS" ]; then
  echo "FAIL: no Running product pod found for release ${RELEASE}" >&2
  exit 1
fi

PRODUCT_POD=""
read -r -a PRODUCT_POD_NAMES <<< "$PRODUCT_PODS"
for POD in "${PRODUCT_POD_NAMES[@]}"; do
  if [ -z "$PRODUCT_POD" ]; then
    PRODUCT_POD="$POD"
  fi
  CONTAINERS=$(kctl -n "$NS" get pod "$POD" \
    -o jsonpath='{.spec.containers[*].name}' 2>/dev/null || echo "")
  CONTAINER_COUNT=$(echo "$CONTAINERS" | wc -w | tr -d ' ')
  echo "  Pod ${POD} containers (${CONTAINER_COUNT}): ${CONTAINERS}"
  if echo "$CONTAINERS" | grep -qw "istio-proxy"; then
    echo "FAIL: Pod ${POD} has istio-proxy sidecar — ambient mode should not inject sidecars" >&2
    exit 1
  fi
  if [ "$CONTAINER_COUNT" -ne 1 ]; then
    echo "FAIL: Pod ${POD} has ${CONTAINER_COUNT} containers (want 1: app only)" >&2
    exit 1
  fi

  REDIRECTION=$(kctl -n "$NS" get pod "$POD" \
    -o jsonpath='{.metadata.annotations.ambient\.istio\.io/redirection}' 2>/dev/null || echo "")
  if [ "$REDIRECTION" != "enabled" ]; then
    echo "FAIL: target pod ${POD} is not marked ambient.istio.io/redirection=enabled" >&2
    exit 1
  fi
done
echo "  ✓ Target product pods are ambient-redirected with one application container"

PRODUCT_IP=$(kctl -n "$NS" get pod "$PRODUCT_POD" \
  -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
if [ -z "$PRODUCT_IP" ]; then
  echo "FAIL: product pod ${PRODUCT_POD} has no pod IP" >&2
  exit 1
fi

PRODUCT_RS=$(kctl -n "$NS" get pod "$PRODUCT_POD" \
  -o jsonpath='{.metadata.ownerReferences[?(@.kind=="ReplicaSet")].name}' 2>/dev/null || echo "")
PRODUCT_WORKLOAD=$(kctl -n "$NS" get replicaset "$PRODUCT_RS" \
  -o jsonpath='{.metadata.ownerReferences[?(@.kind=="Deployment")].name}' 2>/dev/null || echo "")
if [ -z "$PRODUCT_RS" ] || [ -z "$PRODUCT_WORKLOAD" ]; then
  echo "FAIL: could not resolve target deployment for pod ${PRODUCT_POD}" >&2
  exit 1
fi

PRODUCT_SERVICE=$(kctl -n "$NS" get service "$RELEASE" \
  -o jsonpath='{.metadata.name}' 2>/dev/null || echo "")
if [ -z "$PRODUCT_SERVICE" ]; then
  echo "FAIL: product Service ${NS}/${RELEASE} not found" >&2
  exit 1
fi
PRODUCT_SVC="${PRODUCT_SERVICE}.${NS}.svc.cluster.local"

if [ -z "${ARTIFACTS_DIR:-}" ] || [ ! -d "$ARTIFACTS_DIR" ]; then
  echo "FAIL: ARTIFACTS_DIR for the current scenario invocation is unavailable" >&2
  exit 1
fi
PROOF_DIR="$ARTIFACTS_DIR/ambient-proof"
mkdir -p "$ARTIFACTS_DIR/manifests" "$PROOF_DIR"
kctl -n "$NS" get pods -l app.kubernetes.io/instance="$RELEASE" -o yaml \
  > "$ARTIFACTS_DIR/manifests/pods.yaml"
kctl get ns "$NS" -o yaml > "$ARTIFACTS_DIR/manifests/namespace.yaml"

# ──────────────────────────────────────────────────────────────────
# VAL-MSH-007: ambient probe gets 200 + target-bound mTLS confirmed
# ──────────────────────────────────────────────────────────────────
echo "==> VAL-MSH-007: Creating in-mesh probe pod ${PROBE_POD}"
if ! kctl -n "$NS" run "$PROBE_POD" --restart=Never \
  --image=quay.io/curl/curl:8.20.0 --timeout=60s -- sleep 300; then
  echo "FAIL: could not create ambient probe pod ${NS}/${PROBE_POD}" >&2
  exit 1
fi
PROBE_CREATED=true

echo "  Waiting for probe pod to be ready (2m max)"
if ! kctl -n "$NS" wait pod "$PROBE_POD" --for=condition=Ready --timeout=2m; then
  kctl -n "$NS" get pod "$PROBE_POD" -o wide || true
  echo "FAIL: probe pod ${NS}/${PROBE_POD} did not become Ready" >&2
  exit 1
fi

PROBE_CONTAINERS=$(kctl -n "$NS" get pod "$PROBE_POD" \
  -o jsonpath='{.spec.containers[*].name}' 2>/dev/null || echo "")
PROBE_CONTAINER_COUNT=$(echo "$PROBE_CONTAINERS" | wc -w | tr -d ' ')
if [ "$PROBE_CONTAINER_COUNT" -ne 1 ] || echo "$PROBE_CONTAINERS" | grep -qw "istio-proxy"; then
  echo "FAIL: probe pod has unexpected containers: ${PROBE_CONTAINERS}" >&2
  exit 1
fi

PROBE_NODE=$(kctl -n "$NS" get pod "$PROBE_POD" \
  -o jsonpath='{.spec.nodeName}' 2>/dev/null || echo "")
ZT_POD=$(kctl -n istio-system get pods -l app=ztunnel \
  --field-selector="spec.nodeName=${PROBE_NODE},status.phase=Running" \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
if [ -z "$PROBE_NODE" ] || [ -z "$ZT_POD" ]; then
  echo "FAIL: no Running ztunnel found on probe node ${PROBE_NODE:-unknown}" >&2
  exit 1
fi

PF_LOG="$PROOF_DIR/ztunnel-port-forward.log"
: > "$PF_LOG"
kubectl "${KUBE_ARGS[@]}" -n istio-system port-forward --address 127.0.0.1 \
  "pod/${ZT_POD}" :15000 :15020 > "$PF_LOG" 2>&1 &
PF_PID=$!

ADMIN_PORT=""
METRICS_PORT=""
for ATTEMPT in {1..50}; do
  if ! kill -0 "$PF_PID" 2>/dev/null; then
    cat "$PF_LOG" >&2
    echo "FAIL: ztunnel port-forward exited before becoming ready" >&2
    exit 1
  fi
  ADMIN_PORT=$(awk '$1 == "Forwarding" && $2 == "from" && $5 == "15000" {
    split($3, parts, ":"); print parts[length(parts)]; exit
  }' "$PF_LOG")
  METRICS_PORT=$(awk '$1 == "Forwarding" && $2 == "from" && $5 == "15020" {
    split($3, parts, ":"); print parts[length(parts)]; exit
  }' "$PF_LOG")
  if [ -n "$ADMIN_PORT" ] && [ -n "$METRICS_PORT" ]; then
    break
  fi
  sleep 0.1
done
if [ -z "$ADMIN_PORT" ] || [ -z "$METRICS_PORT" ]; then
  cat "$PF_LOG" >&2
  echo "FAIL: ztunnel diagnostic port-forward was not ready within 5s" >&2
  exit 1
fi

CONFIG_DUMP="$PROOF_DIR/ztunnel-config.json"
TARGET_CONFIG_FOUND=false
echo "==> VAL-MSH-006: Verifying target pod in supported ztunnel config_dump"
for ATTEMPT in {1..30}; do
  if ! curl --fail --silent --show-error --max-time 5 \
    "http://127.0.0.1:${ADMIN_PORT}/config_dump" > "$CONFIG_DUMP"; then
    echo "FAIL: supported ztunnel admin /config_dump interface is unavailable" >&2
    exit 1
  fi
  if ! jq -e '.workloads | (type == "object" or type == "array")' \
    "$CONFIG_DUMP" >/dev/null 2>&1; then
    echo "FAIL: ztunnel /config_dump returned an unsupported workload format" >&2
    exit 1
  fi
  if jq -e --arg namespace "$NS" --arg pod "$PRODUCT_POD" \
    --arg workload "$PRODUCT_WORKLOAD" --arg ip "$PRODUCT_IP" '
      [.workloads[]? | select(
        .namespace == $namespace
        and .name == $pod
        and .workloadName == $workload
        and ((.workloadIps // []) | index($ip))
      )] | length == 1
    ' "$CONFIG_DUMP" >/dev/null; then
    TARGET_CONFIG_FOUND=true
    break
  fi
  if [ "$ATTEMPT" -lt 30 ]; then
    sleep 2
  fi
done
if [ "$TARGET_CONFIG_FOUND" != "true" ]; then
  echo "FAIL: target ${NS}/${PRODUCT_POD} (${PRODUCT_IP}) was not found in ztunnel config after 60s" >&2
  exit 1
fi
echo "  ✓ Target pod ${NS}/${PRODUCT_POD} IP ${PRODUCT_IP} is in ztunnel config"

target_mtls_total() {
  local metrics_file="$1"
  # `ns`, not `namespace`: gawk 5 reserves namespace and aborts with a fatal error.
  awk -v ns="$NS" -v service="$PRODUCT_SERVICE" \
    -v service_fqdn="$PRODUCT_SVC" -v workload="$PRODUCT_WORKLOAD" '
      /^istio_tcp_connections_opened_total\{/ &&
      index($0, "reporter=\"source\"") &&
      index($0, "connection_security_policy=\"mutual_tls\"") &&
      index($0, "destination_service=\"" service_fqdn "\"") &&
      index($0, "destination_service_name=\"" service "\"") &&
      index($0, "destination_service_namespace=\"" ns "\"") &&
      index($0, "destination_workload=\"" workload "\"") &&
      index($0, "destination_workload_namespace=\"" ns "\"") {
        total += $NF
      }
      END { printf "%.0f\n", total + 0 }
    ' "$metrics_file"
}

METRICS_BEFORE="$PROOF_DIR/ztunnel-metrics-before.prom"
METRICS_AFTER="$PROOF_DIR/ztunnel-metrics-after.prom"
if ! curl --fail --silent --show-error --max-time 5 \
  "http://127.0.0.1:${METRICS_PORT}/metrics" > "$METRICS_BEFORE"; then
  echo "FAIL: supported ztunnel /metrics interface is unavailable" >&2
  exit 1
fi
MTLS_BEFORE=$(target_mtls_total "$METRICS_BEFORE")

echo "==> Probing product Service over the ambient mesh"
HTTP_CODE="000"
for ATTEMPT in {1..5}; do
  RAW_HTTP_CODE=$(kctl -n "$NS" exec "$PROBE_POD" -- \
    curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
      "http://${PRODUCT_SVC}:${SVC_PORT}/" 2>/dev/null || echo "000")
  HTTP_CODE=$(echo "$RAW_HTTP_CODE" | tail -1 | grep -oE '[0-9]{3}' | tail -1 || echo "000")
  echo "  Attempt ${ATTEMPT}: HTTP response from ambient probe: ${HTTP_CODE}"
  if [ "$HTTP_CODE" = "200" ]; then
    break
  fi
  sleep 3
done
if [ "$HTTP_CODE" != "200" ]; then
  echo "FAIL: expected HTTP 200 from ambient probe, got ${HTTP_CODE}" >&2
  exit 1
fi
echo "  ✓ Ambient probe reached product Service with HTTP 200"

MTLS_AFTER="$MTLS_BEFORE"
for ATTEMPT in {1..10}; do
  if ! curl --fail --silent --show-error --max-time 5 \
    "http://127.0.0.1:${METRICS_PORT}/metrics" > "$METRICS_AFTER"; then
    echo "FAIL: ztunnel /metrics became unavailable after product traffic" >&2
    exit 1
  fi
  MTLS_AFTER=$(target_mtls_total "$METRICS_AFTER")
  if [ "$MTLS_AFTER" -gt "$MTLS_BEFORE" ]; then
    break
  fi
  sleep 1
done
if [ "$MTLS_AFTER" -le "$MTLS_BEFORE" ]; then
  echo "FAIL: no new mutual_tls ztunnel connection metric tied to ${NS}/${PRODUCT_WORKLOAD} via service ${PRODUCT_SVC}" >&2
  exit 1
fi
echo "  ✓ Target-bound mutual_tls connection counter increased ${MTLS_BEFORE} -> ${MTLS_AFTER}"

cat > "$PROOF_DIR/target-evidence.txt" <<EOF
namespace=${NS}
service=${PRODUCT_SVC}
workload=${PRODUCT_WORKLOAD}
pod=${PRODUCT_POD}
pod_ip=${PRODUCT_IP}
ztunnel=${ZT_POD}
http_code=${HTTP_CODE}
mutual_tls_connections_before=${MTLS_BEFORE}
mutual_tls_connections_after=${MTLS_AFTER}
EOF

echo ""
echo "PASS: Istio ambient mesh LIVE integration verified"
echo "  - Namespace labeled istio.io/dataplane-mode=ambient"
echo "  - Target pod ambient redirection and ztunnel workload config verified"
echo "  - Ambient probe returned HTTP 200"
echo "  - Target-bound mutual_tls connection counter increased"
echo "ASSERTION_DEPTH: L3"
echo "ASSERTION_RESULT: PASS"
echo "ASSERTION_DETAIL: {\"namespace\":\"${NS}\",\"service\":\"${PRODUCT_SERVICE}\",\"workload\":\"${PRODUCT_WORKLOAD}\",\"target_pod\":\"${PRODUCT_POD}\",\"target_ip\":\"${PRODUCT_IP}\",\"http_code\":${HTTP_CODE},\"mtls_before\":${MTLS_BEFORE},\"mtls_after\":${MTLS_AFTER}}"
