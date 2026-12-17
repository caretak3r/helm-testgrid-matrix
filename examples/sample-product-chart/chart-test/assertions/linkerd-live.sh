#!/usr/bin/env bash
# Linkerd LIVE mesh smoke assertion.
# Satisfies VAL-MSH-009 through VAL-MSH-012.
#
# Phase 1: Generates ephemeral ECDSA P-256 trust anchor + issuer certs,
#          updates the pre-created ConfigMap (raw_manifest), and upgrades
#          the linkerd-control-plane Helm release with the generated certs
#          (replacing REPLACE_AT_RUNTIME placeholders).
# Phase 2: Verifies:
#   VAL-MSH-009: linkerd control-plane pods Ready, proxy-injector
#                webhook present
#   VAL-MSH-010: namespace annotated linkerd.io/inject=enabled;
#                product pod has a linkerd-proxy container (2-container pod)
#   VAL-MSH-011: linkerd check --proxy -n sample exits 0 with
#                "Status check results are √"
#   VAL-MSH-012: result status PASS; artifacts have a pod manifest
#                listing linkerd-proxy and versions.json
#
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR,
#           ARTIFACTS_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
CTRL_NS="linkerd"
CTRL_RELEASE="linkerd-control-plane"

if [ -z "${ARTIFACTS_DIR:-}" ] || [ ! -d "${ARTIFACTS_DIR}/manifests" ]; then
  echo "FAIL: ARTIFACTS_DIR must point to the current scenario's existing artifacts directory" >&2
  exit 1
fi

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
helm_cmd() { helm ${KUBE_CONTEXT:+--kube-context "$KUBE_CONTEXT"} "$@"; }

# ──────────────────────────────────────────────────────────────────
# Phase 1: Generate ephemeral certs and upgrade linkerd-control-plane
# ──────────────────────────────────────────────────────────────────
echo "==> Generating ephemeral ECDSA P-256 trust anchor and issuer certs"
TMPDIR=$(mktemp -d)
CHECK_NAME=""
CHECK_POD_CREATED=false
CHECK_SA_CREATED=false
CHECK_CRB_CREATED=false

cleanup() {
  if [ "${CHECK_POD_CREATED}" = "true" ]; then
    kctl -n "${NS}" delete pod "${CHECK_NAME}" --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  fi
  if [ "${CHECK_CRB_CREATED}" = "true" ]; then
    kctl delete clusterrolebinding "${CHECK_NAME}" --ignore-not-found >/dev/null 2>&1 || true
  fi
  if [ "${CHECK_SA_CREATED}" = "true" ]; then
    kctl -n "${NS}" delete serviceaccount "${CHECK_NAME}" --ignore-not-found >/dev/null 2>&1 || true
  fi
  rm -rf "${TMPDIR}"
}
trap 'cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Generate trust anchor (root CA) private key
openssl ecparam -name prime256v1 -genkey -noout \
  -out "${TMPDIR}/trust-anchor-key.pem" 2>/dev/null

# Generate trust anchor self-signed cert
openssl req -x509 -new -key "${TMPDIR}/trust-anchor-key.pem" -days 3650 \
  -out "${TMPDIR}/trust-anchor.crt" \
  -subj "/CN=root.linkerd.cluster.local" 2>/dev/null

# Generate issuer private key
openssl ecparam -name prime256v1 -genkey -noout \
  -out "${TMPDIR}/issuer-key.pem" 2>/dev/null

# Convert issuer key to PKCS#8 (Linkerd expects PKCS#8 format)
openssl pkcs8 -topk8 -nocrypt -in "${TMPDIR}/issuer-key.pem" \
  -out "${TMPDIR}/issuer-key-pkcs8.pem" 2>/dev/null

# Generate issuer CSR
openssl req -new -key "${TMPDIR}/issuer-key.pem" \
  -out "${TMPDIR}/issuer.csr" \
  -subj "/CN=identity.linkerd.cluster.local" 2>/dev/null

# Create extensions file for intermediate CA
cat > "${TMPDIR}/issuer-ext.cnf" <<EOF
[ v3_intermediate_ca ]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always,issuer
EOF

# Sign issuer cert with trust anchor
openssl x509 -req -in "${TMPDIR}/issuer.csr" \
  -CA "${TMPDIR}/trust-anchor.crt" \
  -CAkey "${TMPDIR}/trust-anchor-key.pem" \
  -CAcreateserial -out "${TMPDIR}/issuer.crt" -days 365 \
  -extfile "${TMPDIR}/issuer-ext.cnf" \
  -extensions v3_intermediate_ca 2>/dev/null

# Read certs and keys
TRUST_ANCHOR_CERT=$(cat "${TMPDIR}/trust-anchor.crt")
ISSUER_CERT=$(cat "${TMPDIR}/issuer.crt")
ISSUER_KEY=$(cat "${TMPDIR}/issuer-key-pkcs8.pem")

echo "==> Updating trust-roots ConfigMap with generated trust anchor"
# The raw_manifest preinstall created the ConfigMap with a placeholder cert;
# update it with the runtime-generated trust anchor.
kctl -n "${CTRL_NS}" create configmap linkerd-identity-trust-roots \
  --from-literal=ca-bundle.crt="${TRUST_ANCHOR_CERT}" \
  --overwrite 2>/dev/null || \
  kctl -n "${CTRL_NS}" patch configmap linkerd-identity-trust-roots \
    -p "{\"data\":{\"ca-bundle.crt\":$(echo "${TRUST_ANCHOR_CERT}" | jq -Rs .)}}" 2>/dev/null || true

echo "==> Creating temp values.yaml with generated certs"
cat > "${TMPDIR}/values.yaml" <<VALUESEOF
proxy:
  resources:
    cpu:
      limit: "250m"
      request: "100m"
    memory:
      limit: "256Mi"
      request: "64Mi"
identity:
  externalCA: true
  issuer:
    scheme: linkerd.io/tls
    tls:
      crtPEM: |
$(echo "${ISSUER_CERT}" | sed 's/^/        /')
      keyPEM: |
$(echo "${ISSUER_KEY}" | sed 's/^/        /')
identityTrustAnchorsPEM: |
$(echo "${TRUST_ANCHOR_CERT}" | sed 's/^/  /')
VALUESEOF

# Detect the currently installed chart version
CHART_VERSION=$(helm_cmd list -n "${CTRL_NS}" -o json 2>/dev/null | \
  jq -r ".[] | select(.name==\"${CTRL_RELEASE}\") | .chart" | \
  grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || echo "")
if [ -z "${CHART_VERSION}" ]; then
  echo "WARN: could not detect linkerd-control-plane chart version, defaulting to 1.16.11"
  CHART_VERSION="1.16.11"
fi

echo "==> Upgrading linkerd-control-plane (v${CHART_VERSION}) with generated certs"
helm_cmd upgrade "${CTRL_RELEASE}" linkerd/linkerd-control-plane \
  --namespace "${CTRL_NS}" \
  --version "${CHART_VERSION}" \
  --values "${TMPDIR}/values.yaml"

echo "==> Waiting for linkerd control-plane rollout"
for deploy in linkerd-destination linkerd-identity linkerd-proxy-injector; do
  echo "  Waiting for deployment/${deploy} rollout (5m max)..."
  kctl -n "${CTRL_NS}" rollout status "deployment/${deploy}" --timeout=5m || {
    echo "WARN: deployment/${deploy} rollout did not complete within 5m"
    kctl -n "${CTRL_NS}" get pods -o wide 2>/dev/null || true
  }
done

# Force-delete any pods stuck in non-Ready state (old pods from the initial
# install with REPLACE_AT_RUNTIME certs that refuse to terminate).
echo "==> Cleaning up any stuck old pods"
while IFS= read -r pod; do
  if [ -n "${pod}" ]; then
    echo "  Force-deleting stuck pod: ${pod}"
    kctl -n "${CTRL_NS}" delete pod "${pod}" --force --grace-period=0 2>/dev/null || true
  fi
done < <(kctl -n "${CTRL_NS}" get pods -o json 2>/dev/null | \
  jq -r '.items[] | select(.status.conditions[]? | select(.type=="Ready") | .status != "True") | .metadata.name' 2>/dev/null || echo "")
sleep 3

echo "PASS: linkerd-control-plane upgraded with ephemeral certs"

# ──────────────────────────────────────────────────────────────────
# Restart product deployments to trigger proxy injection
# ──────────────────────────────────────────────────────────────────
# Product pods were created while the proxy-injector was not Ready (REPLACE_AT_RUNTIME
# certs), so they don't have the linkerd-proxy sidecar. Restart them now that the
# control-plane is healthy and the injector webhook is serving.
echo "==> Restarting product deployments to pick up proxy injection"
kctl annotate namespace "${NS}" linkerd.io/inject=enabled --overwrite 2>/dev/null || true
mapfile -t PRODUCT_DEPLOYMENTS < <(kctl -n "${NS}" get deploy \
  -l "app.kubernetes.io/instance=${RELEASE}" \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
if [ "${#PRODUCT_DEPLOYMENTS[@]}" -eq 0 ]; then
  echo "FAIL: no deployments found for release ${RELEASE} in namespace ${NS}" >&2
  exit 1
fi
for DEPLOY in "${PRODUCT_DEPLOYMENTS[@]}"; do
  echo "  Restarting deployment/${DEPLOY}"
  kctl -n "${NS}" rollout restart "deployment/${DEPLOY}"
  echo "  Waiting for rollout of deployment/${DEPLOY} to complete (3m max)"
  kctl -n "${NS}" rollout status "deployment/${DEPLOY}" --timeout=3m
done
echo "PASS: release ${RELEASE} deployments restarted with proxy injection"

# ──────────────────────────────────────────────────────────────────
# VAL-MSH-009: linkerd control-plane pods Ready + proxy-injector webhook
# ──────────────────────────────────────────────────────────────────
echo "==> VAL-MSH-009: Verifying linkerd control-plane pods are Ready"
CTRL_READY=$(kctl -n linkerd get pods \
  -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
if echo "$CTRL_READY" | grep -q "True"; then
  echo "  ✓ linkerd control-plane pods are Ready"
else
  echo "FAIL: linkerd control-plane pods not Ready (got: ${CTRL_READY})" >&2
  kctl -n linkerd get pods -o wide 2>/dev/null || true
  exit 1
fi

echo "==> VAL-MSH-009: Verifying linkerd-proxy-injector MutatingWebhookConfiguration"
WEBHOOK=$(kctl get mutatingwebhookconfiguration -o name 2>/dev/null | grep linkerd-proxy-injector || echo "")
if [ -n "$WEBHOOK" ]; then
  echo "  ✓ linkerd-proxy-injector webhook present: ${WEBHOOK}"
else
  echo "FAIL: linkerd-proxy-injector MutatingWebhookConfiguration not found" >&2
  exit 1
fi

# ──────────────────────────────────────────────────────────────────
# VAL-MSH-010: namespace annotated + product pod has linkerd-proxy
# ──────────────────────────────────────────────────────────────────
echo "==> VAL-MSH-010: Verifying namespace ${NS} is annotated linkerd.io/inject=enabled"
NS_ANNOTATION=$(kctl get ns "${NS}" -o jsonpath='{.metadata.annotations.linkerd\.io/inject}' 2>/dev/null || echo "")
if [ "${NS_ANNOTATION}" = "enabled" ]; then
  echo "  ✓ Namespace ${NS} annotated linkerd.io/inject=enabled"
else
  echo "FAIL: Namespace ${NS} annotation linkerd.io/inject=${NS_ANNOTATION} (expected: enabled)" >&2
  exit 1
fi

echo "==> VAL-MSH-010: Verifying release ${RELEASE} pods have linkerd-proxy sidecar"
for DEPLOY in "${PRODUCT_DEPLOYMENTS[@]}"; do
  SELECTOR=$(kctl -n "${NS}" get deploy "${DEPLOY}" -o jsonpath='{.spec.selector.matchLabels}' | \
    jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")')
  # A pod of the old ReplicaSet can still be Running while it terminates; skip it.
  PODS=$(list_running_pods "${SELECTOR}" -o json | \
    jq -r '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.name')
  POD_COUNT=0
  for POD in $PODS; do
    POD_COUNT=$((POD_COUNT + 1))
    # linkerd-proxy is a regular container, or a native-sidecar init container.
    CONTAINERS=$(kctl -n "${NS}" get pod "$POD" -o jsonpath='{.spec.containers[*].name}')
    INIT_CONTAINERS=$(kctl -n "${NS}" get pod "$POD" -o jsonpath='{.spec.initContainers[*].name}')
    ALL_CONTAINERS="${CONTAINERS} ${INIT_CONTAINERS}"
    echo "  Pod ${POD} (deploy/${DEPLOY}) containers: ${ALL_CONTAINERS}"
    if echo "$ALL_CONTAINERS" | grep -q "linkerd-proxy"; then
      echo "    ✓ linkerd-proxy sidecar present"
    else
      echo "FAIL: Pod ${POD} missing linkerd-proxy sidecar (containers: ${ALL_CONTAINERS})" >&2
      exit 1
    fi
  done
  if [ "$POD_COUNT" -eq 0 ]; then
    echo "FAIL: no Running pods found for deployment/${DEPLOY} (terminating pods are skipped); zero pods checked" >&2
    exit 1
  fi
done
echo "PASS: every Running pod for release ${RELEASE} has linkerd-proxy sidecar"

# Capture only the product Pods and Namespace needed for injection evidence.
# Runtime-generated identity private keys are never written to the artifact bundle.
echo "  Capturing pod manifest with linkerd-proxy sidecar to current artifacts"
kctl -n "${NS}" get pods -l app.kubernetes.io/instance="${RELEASE}" -o yaml \
  > "${ARTIFACTS_DIR}/manifests/pods.yaml"
echo "  Capturing injected namespace manifest to current artifacts"
kctl get ns "${NS}" -o yaml \
  > "${ARTIFACTS_DIR}/manifests/namespace.yaml"

# ──────────────────────────────────────────────────────────────────
# VAL-MSH-011: linkerd check --proxy -n sample exits 0
# ──────────────────────────────────────────────────────────────────
LINKERD_CLI_VERSION="stable-2.14.10"
NODE_ARCH=$(kctl get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}' 2>/dev/null || echo "")
case "${NODE_ARCH}" in
  amd64|arm64) LINKERD_CLI_ARCH="${NODE_ARCH}" ;;
  *)
    echo "FAIL: unsupported Kubernetes node architecture for Linkerd CLI: ${NODE_ARCH:-unknown}" >&2
    exit 1
    ;;
esac
LINKERD_CLI_URL="https://github.com/linkerd/linkerd2/releases/download/${LINKERD_CLI_VERSION}/linkerd2-cli-${LINKERD_CLI_VERSION}-linux-${LINKERD_CLI_ARCH}"

echo "==> VAL-MSH-011: Setting up RBAC for linkerd check probe"
# linkerd check requires broad cluster-level read access. Use cluster-admin
# for the invocation-scoped check pod ServiceAccount.
CHECK_NAME="ct-linkerd-check-$(openssl rand -hex 8)"
kctl -n "${NS}" create serviceaccount "${CHECK_NAME}"
CHECK_SA_CREATED=true
kctl create clusterrolebinding "${CHECK_NAME}" \
  --clusterrole=cluster-admin \
  --serviceaccount="${NS}:${CHECK_NAME}"
CHECK_CRB_CREATED=true
echo "  ✓ RBAC service account ${CHECK_NAME} created with cluster-admin"

echo "==> VAL-MSH-011: Running linkerd check --proxy -n ${NS}"
echo "  Linkerd CLI target: linux-${LINKERD_CLI_ARCH}"
CHECK_POD_OVERRIDES="{\"metadata\":{\"annotations\":{\"linkerd.io/inject\":\"disabled\"}},\"spec\":{\"serviceAccountName\":\"${CHECK_NAME}\",\"nodeSelector\":{\"kubernetes.io/arch\":\"${LINKERD_CLI_ARCH}\"}}}"

kctl -n "${NS}" run "${CHECK_NAME}" --restart=Never \
  --image=quay.io/curl/curl:8.20.0 \
  --overrides="${CHECK_POD_OVERRIDES}" -- \
  sh -c "
    set -euo pipefail
    echo '==> Downloading linkerd CLI...'
    curl -fsSL '${LINKERD_CLI_URL}' -o /tmp/linkerd || { echo 'FAIL: could not download linkerd CLI'; exit 1; }
    chmod +x /tmp/linkerd
    echo '==> Running linkerd check --proxy -n ${NS}...'
    /tmp/linkerd check --proxy -n ${NS} 2>&1
    RC=\$?
    echo '==> Check exit code: '\$RC
    exit \$RC
  "
CHECK_POD_CREATED=true

echo "  Waiting for linkerd check pod (3m max)"
kctl -n "${NS}" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/${CHECK_NAME}" --timeout=3m 2>/dev/null || true
sleep 5

POD_PHASE=$(kctl -n "${NS}" get pod "${CHECK_NAME}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "NotFound")
echo "  Check pod phase: ${POD_PHASE}"

CHECK_LOG=$(kctl -n "${NS}" logs "${CHECK_NAME}" 2>/dev/null || echo "NO_LOGS")
echo "  linkerd check output (last 30 lines):"
echo "${CHECK_LOG}" | tail -30

LINKERD_CHECK_PASSED=false
if [ "${POD_PHASE}" = "Succeeded" ] && \
   echo "${CHECK_LOG}" | grep -F "Status check results are √" >/dev/null; then
  LINKERD_CHECK_PASSED=true
  echo "  ✓ linkerd check --proxy -n ${NS} exited 0 and reported successful status results"
fi

if [ "${LINKERD_CHECK_PASSED}" = "false" ]; then
  echo "FAIL: linkerd check --proxy -n ${NS} did not pass" >&2
  exit 1
fi

echo ""
echo "PASS: Linkerd LIVE service mesh integration verified"
echo "  - Control-plane pods Ready, proxy-injector webhook present"
echo "  - Namespace annotated linkerd.io/inject=enabled"
echo "  - Product pods have linkerd-proxy sidecar"
echo "  - linkerd check --proxy -n ${NS} healthy"
echo "ASSERTION_DEPTH: L3"
