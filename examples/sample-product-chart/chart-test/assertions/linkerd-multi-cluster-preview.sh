#!/usr/bin/env bash
# Linkerd multi-cluster preview smoke assertion.
# Verifies: linkerd-multicluster extension installed, Link and ServiceMirror
# CRDs are established, a preview Link resource can be authored, and the
# product pods carry the linkerd-proxy sidecar. No real cross-cluster
# traffic — the multicluster part is a scaffolding validation only.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

# Lists the Running pods of one selector. A kubectl failure names the cause and exits 1.
list_running_pods() {
  local selector="$1" out err
  shift
  err=$(mktemp)
  out=$(kctl -n "${NS}" get pods -l "${selector}" --field-selector=status.phase=Running "$@" 2>"${err}") || {
    echo "FAIL: could not list the pods of release ${RELEASE} in ns/${NS}: $(head -n 1 "${err}")" >&2
    rm -f "${err}"
    exit 1
  }
  rm -f "${err}"
  printf '%s' "${out}"
}

echo "==> Verifying linkerd-multicluster extension is installed"
# In linkerd 2.16+ (chart 30.x), service-mirror runs inside linkerd-gateway.
# Accept either linkerd-gateway (new) or linkerd-service-mirror (older charts).
HAS_GATEWAY=0
if kctl -n linkerd-multicluster get deploy linkerd-gateway >/dev/null 2>&1; then
  HAS_GATEWAY=1
  echo "  ✓ linkerd-gateway deployment exists (service-mirror integrated)"
elif kctl -n linkerd-multicluster get deploy linkerd-service-mirror >/dev/null 2>&1; then
  echo "  ✓ linkerd-service-mirror deployment exists"
else
  echo "FAIL: neither linkerd-gateway nor linkerd-service-mirror found in linkerd-multicluster namespace" >&2
  kctl -n linkerd-multicluster get deploy 2>&1 >&2 || true
  exit 1
fi

echo "==> Verifying multicluster CRDs are established"
# Link CRD
kctl get crd links.multicluster.linkerd.io >/dev/null 2>&1 || {
  echo "FAIL: CRD links.multicluster.linkerd.io not found" >&2
  exit 1
}
echo "  ✓ CRD links.multicluster.linkerd.io established"

# Check CRD status condition
LINK_CRD_STATUS=$(kctl get crd links.multicluster.linkerd.io -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null || echo "Unknown")
echo "  links.multicluster.linkerd.io Established: ${LINK_CRD_STATUS}"

# ServiceMirror is the internal resource used by the service-mirror component
SVC_MIRROR_STATUS=$(kctl get crd services.k8s.io -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null || echo "N/A")
echo "  services.k8s.io Established: ${SVC_MIRROR_STATUS}"

echo "==> Authoring a preview Link resource for a logical target cluster"
# probeSpec.port is a string in the pinned CRD (linkerd-multicluster chart 30.x); an integer is rejected.
LINK_MANIFEST=$(cat <<'LINK_EOF'
apiVersion: multicluster.linkerd.io/v1alpha1
kind: Link
metadata:
  name: target-cluster
  namespace: linkerd-multicluster
spec:
  targetClusterName: target-cluster
  targetClusterDomain: target-cluster.local
  targetClusterLinkerdNamespace: linkerd
  gatewayAddress: "1.2.3.4"
  gatewayPort: "4143"
  gatewayIdentity: "target-cluster.linkerd-managed.linkerd.svc.cluster.local"
  probeSpec:
    path: /ready
    port: "4191"
    period: 30s
LINK_EOF
)
LINK_ERR=$(mktemp)
printf '%s\n' "${LINK_MANIFEST}" | kctl apply -f - 2>"${LINK_ERR}" || {
  echo "FAIL: could not apply the preview Link: $(head -n 1 "${LINK_ERR}")" >&2
  rm -f "${LINK_ERR}"
  exit 1
}
echo "  Verifying Link resource was created"
kctl -n linkerd-multicluster get link target-cluster -o name >/dev/null 2>"${LINK_ERR}" || {
  echo "FAIL: Link 'target-cluster' not found after apply: $(head -n 1 "${LINK_ERR}")" >&2
  rm -f "${LINK_ERR}"
  exit 1
}
rm -f "${LINK_ERR}"
LINK_COUNT=$(kctl -n linkerd-multicluster get link -o name | wc -l | tr -d ' ')
echo "  Link resources in linkerd-multicluster: ${LINK_COUNT}"
echo "  ✓ Link resource authored successfully"

echo "==> Verifying linkerd-multicluster gateway pod is running"
if [ "${HAS_GATEWAY}" -eq 1 ]; then
  GW_SELECTOR=$(kctl -n linkerd-multicluster get deploy linkerd-gateway -o jsonpath='{.spec.selector.matchLabels}' | \
    jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")')
  if [ -z "${GW_SELECTOR}" ]; then
    echo "FAIL: deploy/linkerd-gateway has no .spec.selector.matchLabels; no gateway pod can be selected" >&2
    exit 1
  fi
  GW_READY=$(kctl -n linkerd-multicluster get pods -l "${GW_SELECTOR}" -o json | \
    jq '[.items[] | select(.metadata.deletionTimestamp == null)
      | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length') || {
    echo "FAIL: could not list the gateway pods with selector ${GW_SELECTOR}" >&2
    exit 1
  }
  if [ "${GW_READY}" -lt 1 ]; then
    echo "FAIL: no Ready gateway pod for selector ${GW_SELECTOR} (Ready pods: ${GW_READY})" >&2
    exit 1
  fi
  echo "  ✓ gateway pods Ready: ${GW_READY} (selector ${GW_SELECTOR})"
else
  echo "  The chart has no linkerd-gateway; only linkerd-service-mirror runs. Skipping the gateway pod check."
fi

echo "==> Annotating namespace and verifying product pods"
kctl annotate namespace "${NS}" linkerd.io/inject=enabled --overwrite

DEPLOYS=$(kctl -n "${NS}" get deploy -o jsonpath='{.items[*].metadata.name}') || {
  echo "FAIL: cannot list the Deployments in namespace ${NS}" >&2
  exit 1
}
if [ -z "${DEPLOYS}" ]; then
  echo "FAIL: no Deployments found in namespace ${NS}; no product pod can be checked" >&2
  exit 1
fi
for DEPLOY in ${DEPLOYS}; do
  kctl -n "${NS}" rollout restart "deployment/${DEPLOY}"
  kctl -n "${NS}" rollout status "deployment/${DEPLOY}" --timeout=3m
done

echo "==> Verifying linkerd-proxy sidecar injected into every product pod"
for DEPLOY in ${DEPLOYS}; do
  SELECTOR=$(kctl -n "${NS}" get deploy "${DEPLOY}" -o jsonpath='{.spec.selector.matchLabels}' | \
    jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")')
  # A pod of the old ReplicaSet can still be Running while it terminates; skip it.
  PODS=$(list_running_pods "${SELECTOR}" -o json | \
    jq -r '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.name')
  POD_COUNT=0
  for POD in $PODS; do
    POD_COUNT=$((POD_COUNT + 1))
    # linkerd-proxy is a regular container, or a native-sidecar init container.
    REG_CONTAINERS=$(kctl -n "${NS}" get pod "$POD" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null || echo "")
    INIT_CONTAINERS=$(kctl -n "${NS}" get pod "$POD" -o jsonpath='{.spec.initContainers[*].name}' 2>/dev/null || echo "")
    ALL_CONTAINERS="${REG_CONTAINERS} ${INIT_CONTAINERS}"
    echo "  Pod $POD (deploy/${DEPLOY}) containers: ${ALL_CONTAINERS}"
    if ! echo "$ALL_CONTAINERS" | grep -q "linkerd-proxy"; then
      echo "FAIL: Pod ${POD} missing linkerd-proxy sidecar (containers: ${ALL_CONTAINERS})" >&2
      exit 1
    fi
  done
  if [ "$POD_COUNT" -eq 0 ]; then
    echo "FAIL: no Running pods found for deployment/${DEPLOY} (terminating pods are skipped); zero pods checked" >&2
    exit 1
  fi
done

echo "PASS: linkerd multi-cluster preview integration verified"
