#!/usr/bin/env bash
# MetalLB LoadBalancer smoke assertion.
# Verifies: MetalLB controller+speaker pods Running, owned exclusive Docker
#           network, IPAddressPool and L2Advertisement membership, Service
#           type=LoadBalancer, pool allocation, and HTTP 200 from an
#           invocation-owned Docker probe on the cluster's L2 bridge.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR,
#           CLUSTER_NAME, KIND_EXPERIMENTAL_DOCKER_NETWORK
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
METALLB_NS="metallb"
CURL_IMAGE="quay.io/curl/curl:8.20.0"
PROBE_CONTAINER_ID=""

cleanup_probe() {
  if [ -n "${PROBE_CONTAINER_ID}" ]; then
    docker rm -f "${PROBE_CONTAINER_ID}" >/dev/null 2>&1 || true
  fi
}
trap 'cleanup_probe' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM


kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

ipv4_to_int() {
  local ip="$1" a b c d extra octet
  IFS=. read -r a b c d extra <<< "${ip}"
  [ -z "${extra:-}" ] || return 1
  for octet in "${a:-}" "${b:-}" "${c:-}" "${d:-}"; do
    [[ "${octet}" =~ ^[0-9]+$ ]] || return 1
    [ "$((10#${octet}))" -le 255 ] || return 1
  done
  printf '%u\n' "$(((10#${a} << 24) | (10#${b} << 16) | (10#${c} << 8) | 10#${d}))"
}

int_to_ipv4() {
  local value="$1"
  printf '%d.%d.%d.%d\n' \
    "$(((value >> 24) & 255))" "$(((value >> 16) & 255))" \
    "$(((value >> 8) & 255))" "$((value & 255))"
}

echo "==> Verifying invocation-exclusive kind Docker bridge"
KIND_NETWORK_NAME="${KIND_EXPERIMENTAL_DOCKER_NETWORK:-}"
if [ -z "${KIND_NETWORK_NAME}" ] || [ "${KIND_NETWORK_NAME}" = "kind" ]; then
  echo "FAIL: MetalLB probe requires KIND_EXPERIMENTAL_DOCKER_NETWORK to name an invocation-exclusive bridge, not shared network 'kind'" >&2
  exit 1
fi

NODE_CONTAINER=$(kctl get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
if [ -z "${NODE_CONTAINER}" ]; then
  echo "FAIL: could not resolve a node container from the selected Kubernetes context" >&2
  exit 1
fi
if ! NODE_DETAILS=$(docker container inspect "${NODE_CONTAINER}" 2>/dev/null); then
  echo "FAIL: could not inspect selected node container ${NODE_CONTAINER}" >&2
  exit 1
fi

KIND_CLUSTER_NAME=$(printf '%s' "${NODE_DETAILS}" | jq -r \
  '.[0].Config.Labels["io.x-k8s.kind.cluster"] // empty')
if [ -z "${CLUSTER_NAME:-}" ] || [ "${CLUSTER_NAME}" != "${KIND_CLUSTER_NAME}" ]; then
  echo "FAIL: selected node ${NODE_CONTAINER} belongs to kind cluster '${KIND_CLUSTER_NAME:-unknown}', not requested cluster '${CLUSTER_NAME:-unset}'" >&2
  exit 1
fi
NODE_NETWORK_COUNT=$(printf '%s' "${NODE_DETAILS}" | jq -r \
  '.[0].NetworkSettings.Networks | length')
ACTUAL_NETWORK_NAME=$(printf '%s' "${NODE_DETAILS}" | jq -r \
  '.[0].NetworkSettings.Networks | keys[0] // empty')
if [ "${NODE_NETWORK_COUNT}" -ne 1 ] || [ "${ACTUAL_NETWORK_NAME}" != "${KIND_NETWORK_NAME}" ]; then
  echo "FAIL: selected node ${NODE_CONTAINER} has ambiguous or unexpected Docker network ownership" >&2
  exit 1
fi
if [ "${KIND_NETWORK_NAME}" != "${KIND_CLUSTER_NAME}" ]; then
  echo "FAIL: exclusive Docker network ${KIND_NETWORK_NAME} must match owned cluster ${KIND_CLUSTER_NAME}" >&2
  exit 1
fi

if ! KIND_NETWORK=$(docker network inspect "${KIND_NETWORK_NAME}" 2>/dev/null); then
  echo "FAIL: could not inspect Docker network ${KIND_NETWORK_NAME}" >&2
  exit 1
fi
NETWORK_OWNER=$(printf '%s' "${KIND_NETWORK}" | jq -r \
  '.[0].Labels["helm-testgrid-matrix.owner"] // empty')
if [ "${NETWORK_OWNER}" != "${KIND_CLUSTER_NAME}" ]; then
  echo "FAIL: Docker network ${KIND_NETWORK_NAME} is not owned by cluster ${KIND_CLUSTER_NAME}" >&2
  exit 1
fi
NETWORK_NODE_COUNT=$(printf '%s' "${KIND_NETWORK}" | jq -r --arg node "${NODE_CONTAINER}" \
  '[.[0].Containers[]? | select(.Name == $node)] | length')
if [ "${NETWORK_NODE_COUNT}" -ne 1 ]; then
  echo "FAIL: selected node ${NODE_CONTAINER} is not attached to owned network ${KIND_NETWORK_NAME}" >&2
  exit 1
fi

IPV4_SUBNET_COUNT=$(printf '%s' "${KIND_NETWORK}" | jq -r \
  '[.[0].IPAM.Config[] | select(.Subnet | test("^[0-9]+\\."))] | length')
KIND_SUBNET=$(printf '%s' "${KIND_NETWORK}" | jq -r \
  '[.[0].IPAM.Config[] | select(.Subnet | test("^[0-9]+\\.")) | .Subnet][0] // empty')
if [ "${IPV4_SUBNET_COUNT}" -ne 1 ] || \
   [[ ! "${KIND_SUBNET}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
  echo "FAIL: owned Docker network ${KIND_NETWORK_NAME} did not report one unambiguous IPv4 CIDR" >&2
  exit 1
fi
echo "Owned kind bridge ${KIND_NETWORK_NAME} subnet: ${KIND_SUBNET}"

CIDR_IP="${KIND_SUBNET%/*}"
PREFIX_LENGTH="${KIND_SUBNET#*/}"
if ! CIDR_INT=$(ipv4_to_int "${CIDR_IP}"); then
  echo "FAIL: kind Docker network reported invalid IPv4 CIDR ${KIND_SUBNET}" >&2
  exit 1
fi

case "${PREFIX_LENGTH}" in
  16)
    NETWORK_INT=$((CIDR_INT & 0xFFFF0000))
    POOL_HOST_BASE=65280
    ;;
  24)
    NETWORK_INT=$((CIDR_INT & 0xFFFFFF00))
    POOL_HOST_BASE=0
    ;;
  *)
    echo "FAIL: unsupported kind IPv4 subnet /${PREFIX_LENGTH}; MetalLB probe supports /16 and /24" >&2
    exit 1
    ;;
esac

RESERVED_IPS=$(printf '%s' "${KIND_NETWORK}" | jq -r \
  '.[0] | ([.IPAM.Config[]?.Gateway] + [.Containers[]?.IPv4Address])[]? |
   select(type == "string") | split("/")[0]')

POOL_START_INT=""
for start_host in $(seq 200 235); do
  collision=0
  for ((host = start_host; host < start_host + 16; host++)); do
    candidate=$(int_to_ipv4 "$((NETWORK_INT + POOL_HOST_BASE + host))")
    if printf '%s\n' "${RESERVED_IPS}" | grep -Fxq "${candidate}"; then
      collision=1
      break
    fi
  done
  if [ "${collision}" -eq 0 ]; then
    POOL_START_INT=$((NETWORK_INT + POOL_HOST_BASE + start_host))
    break
  fi
done

if [ -z "${POOL_START_INT}" ]; then
  echo "FAIL: no collision-free 16-address MetalLB pool available in ${KIND_SUBNET}" >&2
  exit 1
fi

POOL_END_INT=$((POOL_START_INT + 15))
POOL_START=$(int_to_ipv4 "${POOL_START_INT}")
POOL_END=$(int_to_ipv4 "${POOL_END_INT}")
POOL_RANGE="${POOL_START}-${POOL_END}"

echo "==> Configuring IPAddressPool from actual kind subnet ${KIND_SUBNET}"
kctl apply -f - <<EOF
---
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: chart-test-pool
  namespace: ${METALLB_NS}
spec:
  addresses:
    - "${POOL_RANGE}"
  autoAssign: true
EOF
echo "Configured IPAddressPool with range: ${POOL_RANGE}"

# Replace any allocation made from the fixture's placeholder pool.
kctl -n "${NS}" patch service "${RELEASE}" --type merge \
  -p "{\"spec\":{\"loadBalancerIP\":\"${POOL_START}\"}}" >/dev/null

echo "==> Waiting for MetalLB controller pod Ready (5m max)"
kctl -n "${METALLB_NS}" wait pod -l app.kubernetes.io/component=controller,app.kubernetes.io/instance=metallb --for=condition=Ready --timeout=5m
echo "PASS: MetalLB controller pod Ready"

echo "==> Waiting for MetalLB speaker pods Ready (5m max)"
kctl -n "${METALLB_NS}" wait pod -l app.kubernetes.io/component=speaker,app.kubernetes.io/instance=metallb --for=condition=Ready --timeout=5m
echo "PASS: MetalLB speaker pods Ready"

echo "==> Verifying IPAddressPool exists"
IP_POOL=$(kctl -n "${METALLB_NS}" get ipaddresspool chart-test-pool -o name 2>/dev/null || echo "")
if [ -n "${IP_POOL}" ]; then
  echo "PASS: IPAddressPool chart-test-pool found"
else
  echo "FAIL: IPAddressPool chart-test-pool not found" >&2
  exit 1
fi

echo "==> Verifying L2Advertisement uses chart-test-pool"
if ! L2_POOLS=$(kctl -n "${METALLB_NS}" get l2advertisement chart-test-l2 \
  -o jsonpath='{.spec.ipAddressPools[*]}' 2>/dev/null); then
  echo "FAIL: L2Advertisement chart-test-l2 not found" >&2
  exit 1
fi
case " ${L2_POOLS} " in
  *" chart-test-pool "*)
    echo "PASS: L2Advertisement chart-test-l2 references chart-test-pool"
    ;;
  *)
    echo "FAIL: L2Advertisement chart-test-l2 does not reference chart-test-pool" >&2
    exit 1
    ;;
esac

echo "==> Waiting for product pod Ready (5m max)"
kctl -n "${NS}" wait pod -l "app.kubernetes.io/instance=${RELEASE}" --for=condition=Ready --timeout=5m
echo "PASS: product pods Ready"

echo "==> Verifying Service has spec.type=LoadBalancer"
SVC_TYPE=$(kctl -n "${NS}" get svc "${RELEASE}" -o jsonpath='{.spec.type}' 2>/dev/null || echo "")
if [ "${SVC_TYPE}" = "LoadBalancer" ]; then
  echo "PASS: Service type=LoadBalancer"
else
  echo "FAIL: Expected Service type=LoadBalancer, got '${SVC_TYPE}'" >&2
  exit 1
fi

echo "==> Waiting for MetalLB to assign an external IP from ${POOL_RANGE} (60s max)"
LB_IP=""
LB_IP_INT=""
for i in $(seq 1 30); do
  LB_IP=$(kctl -n "${NS}" get svc "${RELEASE}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")
  if [ -n "${LB_IP}" ] && LB_IP_INT=$(ipv4_to_int "${LB_IP}") && \
     [ "${LB_IP_INT}" -ge "${POOL_START_INT}" ] && [ "${LB_IP_INT}" -le "${POOL_END_INT}" ]; then
    echo "MetalLB assigned external IP: ${LB_IP}"
    break
  fi
  echo "  Waiting for pool allocation (current: ${LB_IP:-none})... ($i/30)"
  sleep 2
done

if [ -z "${LB_IP_INT}" ] || [ "${LB_IP_INT}" -lt "${POOL_START_INT}" ] || \
   [ "${LB_IP_INT}" -gt "${POOL_END_INT}" ]; then
  echo "FAIL: MetalLB did not assign an IP from ${POOL_RANGE} within 60s (last: ${LB_IP:-none})" >&2
  echo "Service status:" >&2
  kctl -n "${NS}" get svc "${RELEASE}" -o yaml >&2 || true
  exit 1
fi
echo "PASS: MetalLB assigned external IP ${LB_IP}"

echo "==> Verifying assigned IP is within the configured pool"
if [ "${LB_IP_INT}" -ge "${POOL_START_INT}" ] && [ "${LB_IP_INT}" -le "${POOL_END_INT}" ]; then
  echo "PASS: Assigned IP ${LB_IP} is within pool range ${POOL_RANGE}"
else
  echo "FAIL: Assigned IP ${LB_IP} is outside pool range ${POOL_RANGE}" >&2
  exit 1
fi

echo "==> Probing LB endpoint from owned Docker bridge ${KIND_NETWORK_NAME} (expect 200)"
PROBE_CONTAINER_ID=$(docker create \
  --network "${KIND_NETWORK_NAME}" \
  --label "helm-testgrid-matrix.owner=${KIND_CLUSTER_NAME}" \
  --entrypoint curl \
  "${CURL_IMAGE}" \
  -sS -o /dev/null -w '%{http_code}' --max-time 15 \
  "http://${LB_IP}:80/")
if [[ ! "${PROBE_CONTAINER_ID}" =~ ^[0-9a-f]{12,64}$ ]]; then
  echo "FAIL: Docker did not return a valid probe container ID" >&2
  exit 1
fi
PROBE_OWNER=$(docker container inspect "${PROBE_CONTAINER_ID}" | jq -r \
  '.[0].Config.Labels["helm-testgrid-matrix.owner"] // empty')
if [ "${PROBE_OWNER}" != "${KIND_CLUSTER_NAME}" ]; then
  echo "FAIL: Docker probe container ownership does not match cluster ${KIND_CLUSTER_NAME}" >&2
  exit 1
fi

PROBE_START_STATUS=0
HTTP_CODE=$(docker start --attach "${PROBE_CONTAINER_ID}" 2>/dev/null) || PROBE_START_STATUS=$?
PROBE_STATE=$(docker container inspect "${PROBE_CONTAINER_ID}")
PROBE_EXIT_CODE=$(printf '%s' "${PROBE_STATE}" | jq -r '.[0].State.ExitCode // empty')
if [[ ! "${PROBE_EXIT_CODE}" =~ ^[0-9]+$ ]] || \
   [ "${PROBE_START_STATUS}" -ne 0 ] || [ "${PROBE_EXIT_CODE}" -ne 0 ]; then
  echo "FAIL: Docker probe container exited unsuccessfully (docker start: ${PROBE_START_STATUS}, container: ${PROBE_EXIT_CODE:-unknown})" >&2
  exit 1
fi

echo "HTTP response from LB IP: ${HTTP_CODE}"
if [ "${HTTP_CODE}" = "200" ]; then
  echo "PASS: HTTP 200 from externally advertised LB endpoint ${LB_IP}"
else
  echo "FAIL: expected HTTP 200 from externally advertised LB endpoint, got ${HTTP_CODE}" >&2
  exit 1
fi

echo "PASS: MetalLB LoadBalancer integration verified from the exclusive Docker bridge"
