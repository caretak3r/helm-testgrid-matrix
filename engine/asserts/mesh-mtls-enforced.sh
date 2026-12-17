#!/usr/bin/env bash
# DEPTH: L3
# Assert: mesh-mtls-enforced — L3 behavioral assert that proves service mesh mTLS
# enforcement on live Kubernetes clusters.
#
# This assert goes beyond mere presence of a PeerAuthentication or mesh policy
# object: it probes both traffic paths to prove differential STRICT enforcement.
#
# PASS requires BOTH:
#   1. A ready non-mesh probe gets an explicit transport-level rejection from
#      the product Service's ClusterIP.
#   2. An injected in-mesh probe reaches that same ClusterIP with HTTP 200.
# Positive proxy counters are reported as optional negotiation telemetry; their
# absence does not invalidate the behavioral differential.
#
# FAIL paths include:
#   - Any HTTP application response from the plaintext probe.
#   - Probe creation, readiness, inspection, or exec errors.
#
# SKIP (non-failing): when the required platform capability is absent
#   (no mesh installed — no PeerAuthentication CRD for Istio, no Server
#   CRD for Linkerd, no sidecar injection).
#
# Env-var parameterized (no hardcoded consumer names):
#   RELEASE, NAMESPACE, PROJECT_DIR, KUBE_CONTEXT, KUBECONFIG
#
# Scenario fields:
#   namespace          — required, product namespace
#   port              — optional, default 80
#   mesh_type         — optional, "istio" (default) or "linkerd"
#   control_namespace — optional; when omitted, a unique namespace is created
#   curl_image        — optional, curl image for probe (from versions config)
#   timeout           — optional, per-probe timeout (default "120s")
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

SCENARIO="$1"; IDX="$2"

NS=$(yq ".asserts[$IDX].namespace" "$SCENARIO")
PORT=$(yq ".asserts[$IDX].port // 80" "$SCENARIO")
MESH_TYPE=$(yq ".asserts[$IDX].mesh_type // \"istio\"" "$SCENARIO")
CONFIGURED_CTRL_NS=$(yq ".asserts[$IDX].control_namespace // \"\"" "$SCENARIO")
CURL_IMAGE=$(yq ".asserts[$IDX].curl_image // \"quay.io/curl/curl:8.20.0\"" "$SCENARIO")
PTIMEOUT=$(yq ".asserts[$IDX].timeout // \"120s\"" "$SCENARIO")
RELEASE="${RELEASE:-$(yq '.product.release' "$SCENARIO")}"

kubectl_args=()
if [ -n "${KUBE_CONTEXT:-}" ]; then
  kubectl_args+=(--context "$KUBE_CONTEXT")
fi

kctl() { kubectl "${kubectl_args[@]}" "$@"; }

# ── SKIP check: platform capability absent ───────────────────────────────
# Check if any service mesh is installed by verifying CRD presence.
CRD_FOUND=0
case "${MESH_TYPE}" in
  istio)
    if kctl get crd peerauthentications.security.istio.io >/dev/null 2>&1; then
      CRD_FOUND=1
    fi
    ;;
  linkerd)
    if kctl get crd servers.policy.linkerd.io >/dev/null 2>&1; then
      CRD_FOUND=1
    fi
    ;;
  *)
    echo "FAIL: unsupported mesh_type '${MESH_TYPE}' (must be 'istio' or 'linkerd')" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
    ;;
esac

if [ "$CRD_FOUND" -eq 0 ]; then
  echo "SKIP: service mesh platform capability not detected (no ${MESH_TYPE} CRD found)"
  echo "ASSERTION_RESULT: SKIP"
  echo "{\"reason\":\"platform_capability_absent\",\"detail\":\"No ${MESH_TYPE} mesh CRD found — mTLS enforcement cannot be verified\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 0
fi

# ── Phase 1a: Verify STRICT PeerAuthentication / mesh policy is actually in effect ──
echo ""
echo "==> Phase 1a: Verifying STRICT mTLS policy is in effect"

STRICT_POLICY_FOUND=0
case "${MESH_TYPE}" in
  istio)
    # Check for a STRICT PeerAuthentication in the product namespace
    pa_strict=$(kctl -n "${NS}" get peerauthentication -o json 2>/dev/null | \
      jq '[.items[] | select(.spec.mtls.mode == "STRICT")] | length' 2>/dev/null) || pa_strict=0
    if [ "${pa_strict:-0}" -gt 0 ]; then
      STRICT_POLICY_FOUND=1
      echo "  Found ${pa_strict} STRICT PeerAuthentication(s) in namespace ${NS}"
    else
      # Fallback: check for mesh-wide STRICT PeerAuthentication (root namespace or istio-system)
      pa_meshwide=$(kctl -n istio-system get peerauthentication -o json 2>/dev/null | \
        jq '[.items[] | select(.spec.mtls.mode == "STRICT")] | length' 2>/dev/null) || pa_meshwide=0
      if [ "${pa_meshwide:-0}" -gt 0 ]; then
        STRICT_POLICY_FOUND=1
        echo "  Found ${pa_meshwide} mesh-wide STRICT PeerAuthentication(s) in istio-system"
      fi
    fi

    # If no explicit STRICT PeerAuthentication found, check if mesh default is STRICT
    if [ "$STRICT_POLICY_FOUND" -eq 0 ]; then
      # Also check if there's a default mesh-wide policy in the root namespace
      pa_root=$(kctl get peerauthentication --all-namespaces -o json 2>/dev/null | \
        jq '[.items[] | select(.spec.mtls.mode == "STRICT")] | length' 2>/dev/null) || pa_root=0
      if [ "${pa_root:-0}" -gt 0 ]; then
        STRICT_POLICY_FOUND=1
        echo "  Found ${pa_root} STRICT PeerAuthentication(s) cluster-wide"
      fi
    fi
    ;;
  linkerd)
    # Linkerd enables mTLS by default when the mesh is installed.
    # Check for Server resources or verify the proxy injector is running.
    if kctl -n linkerd get deploy linkerd-proxy-injector >/dev/null 2>&1; then
      # Linkerd auto-injects proxies and enforces mTLS by default.
      # Check for any Server resource that would indicate explicit policy,
      # but mTLS is implicitly STRICT in Linkerd.
      srv_count=$(kctl -n "${NS}" get servers -o name 2>/dev/null | wc -l) || srv_count=0
      if [ "${srv_count:-0}" -gt 0 ]; then
        STRICT_POLICY_FOUND=1
        echo "  Found ${srv_count} Server resource(s) in namespace ${NS}"
      else
        # Linkerd's default is mTLS — consider it STRICT when the proxy injector is alive
        STRICT_POLICY_FOUND=1
        echo "  Linkerd proxy injector running (default mTLS enforced)"
      fi
    fi
    ;;
esac

if [ "$STRICT_POLICY_FOUND" -eq 0 ]; then
  echo "FAIL: no STRICT ${MESH_TYPE} mTLS policy detected — PeerAuthentication/Server policy is absent or not STRICT" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

echo "PASS: STRICT mTLS policy is in effect"

# ── Resolve Service endpoint ─────────────────────────────────────────────
SVC_NAME="${RELEASE}"
SVC_IP=$(kctl -n "${NS}" get svc "${SVC_NAME}" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
if [ -z "${SVC_IP}" ] || [ "${SVC_IP}" = "<none>" ]; then
  svc_list=""
  if ! svc_json=$(release_objects "${NS}" "service" json); then
    echo "FAIL: live query failed: release_objects service -n ${NS} (cause above)" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  # Later lookups use -n NS, so a manifest Service in another namespace does not count.
  svc_list=$(printf '%s' "$svc_json" | jq -r --arg ns "${NS}" \
    '[.items[] | select(.metadata.namespace == $ns) | .metadata.name] | join(" ")')
  if [ -z "$svc_list" ]; then
    echo "FAIL: no release-scoped Service found in namespace ${NS}" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  SVC_NAME=$(echo "$svc_list" | awk '{print $1}')
  SVC_IP=$(kctl -n "${NS}" get svc "${SVC_NAME}" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
fi

if [ -z "${SVC_IP}" ] || [ "${SVC_IP}" = "<none>" ]; then
  echo "FAIL: could not resolve ClusterIP for service ${SVC_NAME} in namespace ${NS}" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

PRODUCT_SVC="${SVC_NAME}.${NS}.svc.cluster.local"
echo "Product Service: ${PRODUCT_SVC} (ClusterIP: ${SVC_IP}:${PORT})"

INVOCATION_ID="$(date +%s)-$$-${RANDOM}"
NONMESH_POD="ct-mme-nonmesh-${INVOCATION_ID}"
MESH_POD="ct-mme-mesh-${INVOCATION_ID}"
if [ -n "$CONFIGURED_CTRL_NS" ]; then
  CTRL_NS="$CONFIGURED_CTRL_NS"
else
  CTRL_NS="ct-mme-control-${INVOCATION_ID}"
fi

CTRL_NS_OWNED=0
NONMESH_POD_OWNED=0
MESH_POD_OWNED=0

# Delete only resources whose create command completed successfully.
cleanup_probes() {
  cleanup_status=$?
  trap - EXIT

  if [ "$MESH_POD_OWNED" -eq 1 ]; then
    if ! kctl -n "${NS}" delete pod "${MESH_POD}" --ignore-not-found --timeout=30s >/dev/null 2>&1; then
      echo "WARN: failed to clean up owned pod ${NS}/${MESH_POD}" >&2
    fi
  fi
  if [ "$NONMESH_POD_OWNED" -eq 1 ]; then
    if ! kctl -n "${CTRL_NS}" delete pod "${NONMESH_POD}" --ignore-not-found --timeout=30s >/dev/null 2>&1; then
      echo "WARN: failed to clean up owned pod ${CTRL_NS}/${NONMESH_POD}" >&2
    fi
  fi
  if [ "$CTRL_NS_OWNED" -eq 1 ]; then
    if ! kctl delete namespace "${CTRL_NS}" --ignore-not-found --timeout=30s >/dev/null 2>&1; then
      echo "WARN: failed to clean up owned namespace ${CTRL_NS}" >&2
    fi
  fi

  exit "$cleanup_status"
}
trap 'cleanup_probes' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# The remote shell always exits successfully after curl and prints both values.
# A non-zero kubectl exec status therefore identifies exec/setup failure.
probe_via_pod() {
  local pod_ns="$1"
  local pod_name="$2"

  kctl -n "${pod_ns}" exec "${pod_name}" -c "${pod_name}" -- \
    sh -c "
      http_code=\$(curl -sS -o /dev/null -w \"%{http_code}\" --max-time 15 \"\$1\")
      curl_exit=\$?
      printf 'curl_exit=%s http_code=%s\n' \"\$curl_exit\" \"\$http_code\"
    " sh "http://${SVC_IP}:${PORT}/"
}

echo ""
echo "==> Phase 1: Creating non-mesh control namespace ${CTRL_NS}"
if ! kctl create namespace "${CTRL_NS}"; then
  echo "FAIL: control namespace ${CTRL_NS} must be newly created for this assertion" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
CTRL_NS_OWNED=1

echo "==> Creating non-mesh probe pod ${CTRL_NS}/${NONMESH_POD}"
if ! kctl -n "${CTRL_NS}" run "${NONMESH_POD}" --restart=Never \
  --image="${CURL_IMAGE}" --pod-running-timeout="${PTIMEOUT}" -- \
  sleep 300; then
  echo "FAIL: could not create non-mesh probe pod ${CTRL_NS}/${NONMESH_POD}" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
NONMESH_POD_OWNED=1

echo "  Waiting for non-mesh probe pod to be ready (${PTIMEOUT} max)"
if ! kctl -n "${CTRL_NS}" wait pod "${NONMESH_POD}" \
  --for=condition=Ready --timeout="${PTIMEOUT}"; then
  echo "FAIL: non-mesh probe pod ${CTRL_NS}/${NONMESH_POD} did not become Ready" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

if ! NONMESH_CONTAINERS=$(kctl -n "${CTRL_NS}" get pod "${NONMESH_POD}" \
  -o jsonpath='{.spec.containers[*].name} {.spec.initContainers[*].name}'); then
  echo "FAIL: could not inspect the non-mesh probe pod" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
if echo "$NONMESH_CONTAINERS" | grep -Eq '(^|[[:space:]])(istio-proxy|linkerd-proxy)([[:space:]]|$)'; then
  echo "FAIL: control probe pod was mesh-injected and cannot prove plaintext rejection" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

# ── Phase 2: Non-mesh (plaintext) probe — MUST be rejected under STRICT ──
echo ""
echo "==> Phase 2: Non-mesh plaintext probe (expect transport rejection)"
NONMESH_RESULT=""
if ! NONMESH_RESULT=$(probe_via_pod "${CTRL_NS}" "${NONMESH_POD}"); then
  echo "FAIL: could not execute the non-mesh plaintext probe" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
if [[ "$NONMESH_RESULT" =~ ^curl_exit=([0-9]+)[[:space:]]http_code=([0-9]{3})$ ]]; then
  NONMESH_CURL_EXIT="${BASH_REMATCH[1]}"
  NONMESH_CODE="${BASH_REMATCH[2]}"
else
  echo "FAIL: malformed non-mesh probe result: ${NONMESH_RESULT}" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

echo "Non-mesh plaintext probe: curl exit ${NONMESH_CURL_EXIT}, HTTP code ${NONMESH_CODE}"

# curl 35/52/55/56 are TLS-connect, empty-reply, send, and receive/reset
# failures. Requiring HTTP 000 prevents an application response from passing.
case "${NONMESH_CURL_EXIT}:${NONMESH_CODE}" in
  35:000|52:000|55:000|56:000)
    echo "PASS: non-mesh plaintext probe REJECTED at the transport layer (curl_exit=${NONMESH_CURL_EXIT}, http_code=${NONMESH_CODE})"
    ;;
  0:*)
    echo "FAIL: plaintext probe reached the HTTP application (HTTP ${NONMESH_CODE}); mTLS transport rejection is not proven" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
    ;;
  *)
    echo "FAIL: plaintext probe failed without a documented mTLS transport rejection (curl_exit=${NONMESH_CURL_EXIT}, http_code=${NONMESH_CODE})" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
    ;;
esac

# ── Phase 3: Create in-mesh probe pod (with sidecar) ────────────────────
echo ""
echo "==> Phase 3: Setting up in-mesh probe pod ${NS}/${MESH_POD}"

case "${MESH_TYPE}" in
  istio)
    echo "  Waiting for istio-sidecar-injector webhook (up to 60s)"
    WEBHOOK_READY=0
    for _wi in $(seq 1 20); do
      if kctl get mutatingwebhookconfiguration istio-sidecar-injector >/dev/null 2>&1; then
        WEBHOOK_READY=1
        echo "  istio-sidecar-injector webhook registered"
        break
      fi
      sleep 3
    done
    if [ "$WEBHOOK_READY" -eq 0 ]; then
      echo "FAIL: istio-sidecar-injector webhook not found after 60s" >&2
      echo "ASSERTION_RESULT: FAIL"
      exit 1
    fi
    sleep 5
    if ! kctl -n "${NS}" run "${MESH_POD}" --restart=Never \
      --image="${CURL_IMAGE}" --pod-running-timeout="${PTIMEOUT}" \
      --overrides='{"metadata":{"annotations":{"sidecar.istio.io/inject":"true"}}}' -- \
      sleep 300; then
      echo "FAIL: could not create in-mesh probe pod ${NS}/${MESH_POD}" >&2
      echo "ASSERTION_RESULT: FAIL"
      exit 1
    fi
    ;;
  linkerd)
    if ! kctl -n "${NS}" run "${MESH_POD}" --restart=Never \
      --image="${CURL_IMAGE}" --pod-running-timeout="${PTIMEOUT}" \
      --annotations="linkerd.io/inject=enabled" -- \
      sleep 300; then
      echo "FAIL: could not create in-mesh probe pod ${NS}/${MESH_POD}" >&2
      echo "ASSERTION_RESULT: FAIL"
      exit 1
    fi
    ;;
esac
MESH_POD_OWNED=1

echo "  Waiting for in-mesh probe pod to be ready (${PTIMEOUT} max)"
if ! kctl -n "${NS}" wait pod "${MESH_POD}" \
  --for=condition=Ready --timeout="${PTIMEOUT}"; then
  echo "FAIL: in-mesh probe pod ${NS}/${MESH_POD} did not become Ready" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

# ── Phase 3b: Verify sidecar injection ──────────────────────────────────
echo ""
echo "==> Phase 3b: Verifying sidecar was injected into in-mesh probe pod"

SIDECAR_FOUND=0
# Check BOTH spec.containers and spec.initContainers for the sidecar.
# Istio 1.25+ on K8s 1.28+ uses native sidecar injection (initContainer
# with restartPolicy=Always), so istio-proxy appears in spec.initContainers.
if ! REG_CONTAINERS=$(kctl -n "${NS}" get pod "${MESH_POD}" \
  -o jsonpath='{.spec.containers[*].name}'); then
  echo "FAIL: could not inspect regular containers for in-mesh probe pod" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
if ! INIT_CONTAINERS=$(kctl -n "${NS}" get pod "${MESH_POD}" \
  -o jsonpath='{.spec.initContainers[*].name}'); then
  echo "FAIL: could not inspect init containers for in-mesh probe pod" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
ALL_CONTAINERS="${REG_CONTAINERS} ${INIT_CONTAINERS}"
CONTAINER_COUNT=$(echo "$ALL_CONTAINERS" | wc -w | tr -d ' ')
if [ "${CONTAINER_COUNT:-0}" -ge 2 ] && echo "$ALL_CONTAINERS" | grep -q "istio-proxy\|linkerd-proxy"; then
  SIDECAR_FOUND=1
  echo "  Pod has ${CONTAINER_COUNT} total containers (regular + init): ${ALL_CONTAINERS}"
  echo "  Sidecar injection confirmed"
else
  echo "WARN: in-mesh probe pod has only ${CONTAINER_COUNT:-0} total container(s) — sidecar may not be injected"
  echo "  spec.containers: ${REG_CONTAINERS}"
  echo "  spec.initContainers: ${INIT_CONTAINERS}"
fi

# ── Phase 4: In-mesh probe — MUST succeed over auto-upgraded mTLS ────────
echo ""
echo "==> Phase 4: In-mesh probe (expect HTTP 200 via auto-upgraded mTLS)"
MESH_RESULT=""
if ! MESH_RESULT=$(probe_via_pod "${NS}" "${MESH_POD}"); then
  echo "FAIL: could not execute the in-mesh probe" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
if [[ "$MESH_RESULT" =~ ^curl_exit=([0-9]+)[[:space:]]http_code=([0-9]{3})$ ]]; then
  MESH_CURL_EXIT="${BASH_REMATCH[1]}"
  MESH_CODE="${BASH_REMATCH[2]}"
else
  echo "FAIL: malformed in-mesh probe result: ${MESH_RESULT}" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

echo "In-mesh probe: curl exit ${MESH_CURL_EXIT}, HTTP code ${MESH_CODE}"

if [ "${MESH_CURL_EXIT}" = "0" ] && [ "${MESH_CODE}" = "200" ]; then
  echo "PASS: in-mesh probe reached product Service with HTTP 200 via auto-upgraded mTLS"
else
  echo "FAIL: expected curl exit 0 and HTTP 200 from in-mesh probe, got curl exit ${MESH_CURL_EXIT} and HTTP ${MESH_CODE}" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

# ── Phase 4b: Collect optional mTLS negotiation telemetry ───────────────
echo ""
echo "==> Phase 4b: Collecting optional mTLS negotiation telemetry"

MTLS_EVIDENCE="unavailable"
case "${MESH_TYPE}" in
  istio)
    _stats_raw=$(kctl -n "${NS}" exec "${MESH_POD}" -c istio-proxy -- \
      pilot-agent request GET stats 2>/dev/null) || _stats_raw=""
    ssl_handshakes=$(printf '%s\n' "$_stats_raw" | \
      awk '/ssl[.]handshake/ && $NF ~ /^[0-9]+([.][0-9]+)?$/ && ($NF + 0) > 0 { if (found < 5) print; found++ }')
    if [ -n "$ssl_handshakes" ]; then
      MTLS_EVIDENCE=$(printf '%s' "$ssl_handshakes" | tr '\n' ';')
      echo "  Envoy SSL handshake stats:"
      printf '%s' "$ssl_handshakes" | while IFS= read -r line; do echo "    $line"; done
      echo "  mTLS negotiation confirmed via positive Envoy ssl.handshake counters"
    else
      _listeners_raw=$(kctl -n "${NS}" exec "${MESH_POD}" -c istio-proxy -- \
        pilot-agent request GET listeners 2>/dev/null) || _listeners_raw=""
      listeners_mtls=$(printf '%s' "$_listeners_raw" | grep -c 'ssl') || listeners_mtls=0
      if [ "$listeners_mtls" -gt 0 ]; then
        echo "  Envoy SSL listeners: ${listeners_mtls} (configuration only; not negotiation telemetry)"
      fi
      echo "  mTLS negotiation telemetry unavailable: no positive Envoy ssl.handshake counters"
    fi
    ;;
  linkerd)
    _l5d_raw=$(kctl -n "${NS}" exec "${MESH_POD}" -c linkerd-proxy -- \
      curl -s http://localhost:4191/metrics 2>/dev/null) || _l5d_raw=""
    l5d_mtls=$(printf '%s\n' "$_l5d_raw" | \
      awk '/tls_connection/ && $NF ~ /^[0-9]+([.][0-9]+)?$/ && ($NF + 0) > 0 { if (found < 5) print; found++ }')
    if [ -n "$l5d_mtls" ]; then
      MTLS_EVIDENCE=$(printf '%s' "$l5d_mtls" | tr '\n' ';')
      echo "  Linkerd proxy TLS connection metrics:"
      printf '%s' "$l5d_mtls" | while IFS= read -r line; do echo "    $line"; done
      echo "  mTLS negotiation confirmed via positive Linkerd TLS connection counters"
    else
      echo "  mTLS negotiation telemetry unavailable: no positive Linkerd TLS connection counters"
    fi
    ;;
esac

# ── Report; the EXIT trap cleans up the exact owned resources ───────────

# Final verification: sidecar must have been injected for a valid mTLS PASS
if [ "$SIDECAR_FOUND" -eq 0 ]; then
  echo "FAIL: in-mesh probe succeeded but no sidecar was injected — mTLS negotiation is unproven" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

echo ""
echo "PASS: mesh mTLS differential enforcement verified (STRICT policy=active, plaintext=rejected, injected_mesh=success, sidecar=present, telemetry=\"${MTLS_EVIDENCE:0:200}\")"
echo "ASSERTION_RESULT: PASS"
jq -nc \
  --arg nonmesh_code "$NONMESH_CODE" \
  --arg nonmesh_curl_exit "$NONMESH_CURL_EXIT" \
  --arg mesh_code "$MESH_CODE" \
  --arg mesh_curl_exit "$MESH_CURL_EXIT" \
  --arg service "$SVC_NAME" \
  --arg namespace "$NS" \
  --arg mesh_type "$MESH_TYPE" \
  --arg mtls_evidence "${MTLS_EVIDENCE:0:200}" \
  '{nonmesh_code: $nonmesh_code, nonmesh_curl_exit: $nonmesh_curl_exit, mesh_code: $mesh_code, mesh_curl_exit: $mesh_curl_exit, service: $service, namespace: $namespace, mesh_type: $mesh_type, strict_policy: "yes", sidecar_injected: "yes", mtls_evidence: $mtls_evidence}' \
  | sed 's/^/ASSERTION_DETAIL: /'
cleanup_probes
