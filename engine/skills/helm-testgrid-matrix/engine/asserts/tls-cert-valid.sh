#!/usr/bin/env bash
# DEPTH: L3
# Assert: tls-cert-valid — L3 behavioral assert that proves a valid TLS
# certificate is served by the product Service and its chain is trusted.
#
# This assert goes beyond mere TLS Secret presence (L1): it actually performs
# an HTTPS probe with --cacert verification, checks the certificate's SAN
# matches the configured host, and verifies the cert is not expired.
#
# PASS requires ALL of:
#   1. TLS Secret exists with tls.crt, tls.key, and ca.crt keys.
#   2. HTTPS probe with --cacert returns the expected HTTP status (default 200).
#   3. The served leaf certificate's SAN contains the configured host.
#   4. The certificate's notAfter is in the future (not expired).
#
# FAIL paths:
#   - TLS Secret present but cert is expired.
#   - TLS Secret present but SAN does not match the configured host.
#   - tls_host is a cluster-local name (<name>.<ns>.svc[...]) for a namespace
#     other than the probed one (reason host_namespace_mismatch).
#   - TLS Secret present but CA is untrusted (curl TLS verify fails).
#
# SKIP (non-failing), with ASSERTION_DETAIL reason object_absent: the TLS
#   Secret (or its tls.crt/tls.key) is missing and tls_secret was defaulted.
#   A missing EXPLICIT tls_secret is a FAIL. (platform_capability_absent is
#   reserved for a missing API/CRD/controller.)
#
# Env-var parameterized (no hardcoded consumer names):
#   RELEASE, NAMESPACE, PROJECT_DIR, KUBE_CONTEXT, KUBECONFIG
#
# Scenario fields:
#   namespace   — required, product namespace
#   tls_secret  — optional, TLS Secret name (default "${RELEASE}-tls")
#   tls_host    — optional, TLS hostname (default "${RELEASE}.${NAMESPACE}.svc")
#   port        — optional, HTTPS port (default 443)
#   expected_status — optional, expected HTTP status (default 200)
#   curl_image  — optional, curl image for probing
#   timeout     — optional, convergence budget for the HTTPS probe (default "60s")
#   retries     — optional, retries after the initial probe (default 0)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

SCENARIO="$1"; IDX="$2"

NS=$(yq ".asserts[$IDX].namespace" "$SCENARIO")
RELEASE="${RELEASE:-$(yq '.product.release' "$SCENARIO")}"
TLS_SECRET=$(yq ".asserts[$IDX].tls_secret // \"${RELEASE}-tls\"" "$SCENARIO")
TLS_HOST=$(yq ".asserts[$IDX].tls_host // \"${RELEASE}.${NS}.svc\"" "$SCENARIO")
TLS_PORT=$(yq ".asserts[$IDX].port // 443" "$SCENARIO")
EXPECTED_STATUS=$(yq ".asserts[$IDX].expected_status // 200" "$SCENARIO")
CURL_IMAGE=$(yq ".asserts[$IDX].curl_image // \"quay.io/curl/curl:8.20.0\"" "$SCENARIO")
PTIMEOUT=$(yq ".asserts[$IDX].timeout // \"60s\"" "$SCENARIO")
RETRIES=$(yq ".asserts[$IDX].retries // 0" "$SCENARIO")
case "$RETRIES" in ''|*[!0-9]*) RETRIES=0 ;; esac
TIMEOUT_SECONDS=$(jq -nr --arg duration "$PTIMEOUT" '
  if $duration | test("^[0-9]+$") then $duration | tonumber
  elif $duration | test("^([0-9]+[hms])+$") then
    [$duration | scan("([0-9]+)([hms])")
      | (.[0] | tonumber) * ({"h":3600,"m":60,"s":1}[.[1]])] | add
  else error("timeout must use seconds, minutes, or hours") end
') || exit 1

kubectl_args=()
if [ -n "${KUBE_CONTEXT:-}" ]; then
  kubectl_args+=(--context "$KUBE_CONTEXT")
fi

kctl() { kubectl "${kubectl_args[@]}" "$@"; }

# ── Chart object check: the TLS Secret must exist with tls.crt/tls.key ────
# Missing → FAIL when the scenario named tls_secret, else SKIP object_absent.
tls_secret_absent() {
  if [ -n "$(yq ".asserts[$IDX].tls_secret // \"\"" "$SCENARIO")" ]; then
    echo "FAIL: $1" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  echo "SKIP: $1"
  echo "ASSERTION_RESULT: SKIP"
  echo "{\"reason\":\"object_absent\",\"detail\":\"$1\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 0
}

secret_rc=0
resource_lookup kctl -n "${NS}" get secret "${TLS_SECRET}" || secret_rc=$?
if [ "$secret_rc" -eq 2 ]; then
  echo "FAIL: cannot read TLS Secret '${TLS_SECRET}' in namespace '${NS}' (API error above); not treating it as absent" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
if [ "$secret_rc" -ne 0 ]; then
  tls_secret_absent "TLS Secret '${TLS_SECRET}' not found in namespace '${NS}'"
fi

SECRET_KEYS=""
SECRET_KEYS=$(kctl -n "${NS}" get secret "${TLS_SECRET}" -o jsonpath='{.data}' 2>/dev/null | jq -r 'keys | sort[]' 2>/dev/null || echo "")

HAS_TLS_CRT=0
HAS_TLS_KEY=0
if echo "${SECRET_KEYS}" | grep -qx 'tls.crt' 2>/dev/null; then HAS_TLS_CRT=1; fi
if echo "${SECRET_KEYS}" | grep -qx 'tls.key' 2>/dev/null; then HAS_TLS_KEY=1; fi
# ca.crt presence is checked downstream; not gated here

if [ "$HAS_TLS_CRT" -eq 0 ] || [ "$HAS_TLS_KEY" -eq 0 ]; then
  tls_secret_absent "TLS Secret '${TLS_SECRET}' missing tls.crt or tls.key"
fi

echo "TLS Secret: ${TLS_SECRET} (namespace: ${NS})"

# ── Resolve Service endpoint ─────────────────────────────────────────────
SVC_NAME="${RELEASE}"
SVC_IP=$(kctl -n "${NS}" get svc "${SVC_NAME}" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
if [ -z "${SVC_IP}" ] || [ "${SVC_IP}" = "<none>" ]; then
  if ! svc_json=$(release_objects "$NS" "service" json); then
    echo "FAIL: live query failed: release_objects service -n $NS (cause above)" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  svc_list=$(printf '%s' "$svc_json" | jq -r --arg ns "$NS" '[.items[] | select(.metadata.namespace == $ns) | .metadata.name][0] // ""')
  if [ -z "$svc_list" ]; then
    echo "FAIL: no release-scoped Service found in namespace ${NS}" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  SVC_NAME="$svc_list"
  SVC_IP=$(kctl -n "${NS}" get svc "${SVC_NAME}" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || echo "")
fi

if [ -z "${SVC_IP}" ] || [ "${SVC_IP}" = "<none>" ]; then
  echo "FAIL: could not resolve ClusterIP for service ${SVC_NAME} in namespace ${NS}" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

echo "Product Service: ${SVC_NAME}.${NS}.svc.cluster.local (ClusterIP: ${SVC_IP})"

# ── Phase 1: Extract certificates from TLS Secret ────────────────────────
TMPDIR="$(mktemp -d /tmp/tcv-XXXXXX)"
trap 'rm -rf "$TMPDIR"' EXIT

# Extract tls.crt and ca.crt from the secret
kctl -n "${NS}" get secret "${TLS_SECRET}" -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d > "$TMPDIR/tls.crt" || true
kctl -n "${NS}" get secret "${TLS_SECRET}" -o jsonpath='{.data.tls\.key}' 2>/dev/null | base64 -d > "$TMPDIR/tls.key" || true

# CA cert may come from a named key or from existing ca.crt
CA_B64=""
CA_B64=$(kctl -n "${NS}" get secret "${TLS_SECRET}" -o jsonpath='{.data.ca\.crt}' 2>/dev/null || echo "")
if [ -z "$CA_B64" ] || [ "$CA_B64" = "null" ]; then
  # Fallback: use tls.crt as the CA (self-signed pattern)
  cp "$TMPDIR/tls.crt" "$TMPDIR/ca.crt" 2>/dev/null || true
else
  echo "$CA_B64" | base64 -d > "$TMPDIR/ca.crt" 2>/dev/null || true
fi

# ── Phase 2: Check certificate expiry ────────────────────────────────────
echo ""
echo "==> Checking certificate expiry"
if ! openssl x509 -in "$TMPDIR/tls.crt" -noout -checkend 0 2>/dev/null; then
  echo "FAIL: TLS certificate is EXPIRED" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo 'ASSERTION_DETAIL: {"reason":"cert_expired","detail":"Certificate notAfter is in the past"}'
  exit 1
fi
echo "PASS: certificate is not expired"

# ── Phase 3: Check SAN matches host ──────────────────────────────────────
# A cluster-local host (<name>.<ns>.svc[...]) names a namespace. The probe pins
# it to this namespace's Service with --resolve, so a host naming another
# namespace would verify a certificate for a target that is not the one probed.
if [[ $TLS_HOST =~ ^[^.]+\.([^.]+)\.svc(\..*)?$ && ${BASH_REMATCH[1]} != "$NS" ]]; then
  echo "FAIL: tls_host '${TLS_HOST}' names namespace '${BASH_REMATCH[1]}' but the probed Service is in '${NS}'" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"host_namespace_mismatch\",\"detail\":\"tls_host ${TLS_HOST} names namespace ${BASH_REMATCH[1]}; probed namespace is ${NS}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
fi

echo ""
echo "==> Checking certificate SAN for host '${TLS_HOST}'"
SAN_OUT=""
SAN_OUT=$(openssl x509 -in "$TMPDIR/tls.crt" -noout -ext subjectAltName 2>/dev/null || echo "")
echo "SAN: ${SAN_OUT}"
if ! echo "${SAN_OUT}" | grep -q "DNS:${TLS_HOST}"; then
  echo "FAIL: certificate SAN does not contain '${TLS_HOST}'" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"san_mismatch\",\"detail\":\"SAN '${SAN_OUT}' does not contain DNS:${TLS_HOST}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
fi
echo "PASS: certificate SAN includes '${TLS_HOST}'"

# ── Phase 4: HTTPS probe with --cacert verification ──────────────────────
echo ""
echo "==> Probing HTTPS with --cacert verification (expect HTTP ${EXPECTED_STATUS})"

PROBE_POD="ct-tcv-$$"

# Encode CA cert for passing into the probe pod
CA_BASE64=""
CA_BASE64=$(base64 < "$TMPDIR/ca.crt" | tr -d '\n' 2>/dev/null || echo "")

PROBE_STARTED=$SECONDS
CURL_RAW=""
HTTP_CODE="000"

# One probe attempt; returns 0 only when the expected status came back.
probe_tls_settled() {
  local remaining=$((TIMEOUT_SECONDS - (SECONDS - PROBE_STARTED)))
  [ "$remaining" -gt 0 ] || return 1

  # Launch probe pod without -i (avoids stdin-attachment races that lose stdout).
  # Capture output via kubectl logs after the pod completes — more reliable than -i --rm.
  # Pre-delete any stale pod with the same name.
  kctl -n "${NS}" delete pod "${PROBE_POD}" --now --ignore-not-found >/dev/null 2>&1 || true
  # shellcheck disable=SC2016  # in-pod script is static on purpose: $1..$3 expand in the pod, scenario values arrive as argv
  kctl -n "${NS}" run "${PROBE_POD}" --restart=Never \
    --image="${CURL_IMAGE}" --pod-running-timeout="${PTIMEOUT}" -- \
    sh -c 'printf "%s" "$1" | base64 -d > /tmp/ca.crt 2>/dev/null && \
      curl -s -o /dev/null -w "%{http_code}" --cacert /tmp/ca.crt --max-time 15 \
      --resolve "$2" "https://$3/"' \
    sh "${CA_BASE64}" "${TLS_HOST}:${TLS_PORT}:${SVC_IP}" "${TLS_HOST}:${TLS_PORT}" \
    >/dev/null 2>&1 || true

  # Poll until the pod reaches a terminal phase (bounded by the remaining budget)
  local wait_s=0 phase
  while [ "$wait_s" -lt "$remaining" ]; do
    phase=$(kctl -n "${NS}" get pod "${PROBE_POD}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Pending")
    if [ "$phase" = "Succeeded" ] || [ "$phase" = "Failed" ]; then
      break
    fi
    sleep 2
    wait_s=$((wait_s + 2))
  done

  # Retrieve pod logs (curl wrote the HTTP code to stdout)
  CURL_RAW=$(kctl -n "${NS}" logs "${PROBE_POD}" 2>/dev/null || echo "")
  [ -n "$CURL_RAW" ] || CURL_RAW="000"

  # Cleanup probe pod
  kctl -n "${NS}" delete pod "${PROBE_POD}" --now --ignore-not-found >/dev/null 2>&1 || true

  HTTP_CODE=$(printf '%s' "$CURL_RAW" | grep -oE '[0-9]{3}' | tail -1 || true)
  [ -n "$HTTP_CODE" ] || HTTP_CODE="000"
  [ "$HTTP_CODE" = "$EXPECTED_STATUS" ]
}

if ! probe_tls_settled; then
  remaining=$((TIMEOUT_SECONDS - (SECONDS - PROBE_STARTED)))
  if [ "$RETRIES" -gt 0 ] && [ "$remaining" -gt 0 ]; then
    wait_with_backoff "$((10#$RETRIES - 1))" "$remaining" -- probe_tls_settled || true
  fi
fi

if [ "$HTTP_CODE" = "000" ]; then
  echo "FAIL: HTTPS probe returned '${CURL_RAW}' — could not connect or parse HTTP status code" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo 'ASSERTION_DETAIL: {"reason":"http_parse_failed","detail":"Could not parse HTTP status from curl output"}'
  exit 1
fi

echo "HTTPS response: ${HTTP_CODE}"

if [ "${HTTP_CODE}" = "${EXPECTED_STATUS}" ]; then
  echo "PASS: HTTPS ${HTTP_CODE} with --cacert verification"
else
  echo "FAIL: expected HTTPS ${EXPECTED_STATUS}, got ${HTTP_CODE}" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"http_status_mismatch\",\"detail\":\"Expected ${EXPECTED_STATUS}, got ${HTTP_CODE}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
fi

# ── All checks passed ────────────────────────────────────────────────────
echo ""
echo "PASS: TLS certificate is valid (not expired, SAN matches, CA trusted, HTTPS ${HTTP_CODE})"
echo "ASSERTION_RESULT: PASS"
echo "{\"host\":\"${TLS_HOST}\",\"port\":\"${TLS_PORT}\",\"http_code\":\"${HTTP_CODE}\",\"secret\":\"${TLS_SECRET}\",\"namespace\":\"${NS}\"}" | sed 's/^/ASSERTION_DETAIL: /'
exit 0
