#!/usr/bin/env bash
# DEPTH: L3
# Assert: ingress-routes-traffic — L3 behavioral assert that proves an
# Ingress controller actually routes traffic to the product backend.
#
# This assert goes beyond mere Ingress object presence (L1): it probes through
# the ingress controller data-plane to verify traffic reaches the product Service
# and returns the expected HTTP status.
#
# PASS requires:
#   1. Ingress object exists with the configured ingressClassName.
#   2. Ingress controller pod is Ready and reachable.
#   3. Probe through the controller with Host header returns the expected HTTP status.
#
# FAIL paths:
#   - Ingress object exists but controller returns 503 (no upstream).
#   - Ingress object exists but controller returns 404 (default backend).
#   - Ingress object exists but no controller pod found.
#
# SKIP (non-failing), with ASSERTION_DETAIL reason:
#   platform_capability_absent — no networking.k8s.io Ingress API in the cluster.
#   object_absent — the API exists but no Ingress was found and ingress_name
#                   was defaulted. A missing EXPLICIT ingress_name is a FAIL.
#
# Env-var parameterized (no hardcoded consumer names):
#   RELEASE, NAMESPACE, PROJECT_DIR, KUBE_CONTEXT, KUBECONFIG
#
# Scenario fields:
#   namespace            — required, product namespace
#   ingress_host         — optional, Host header value (default "${RELEASE}.${NAMESPACE}.svc")
#   ingress_name         — optional, Ingress object name (default "${RELEASE}")
#   controller_namespace — optional, namespace of the ingress controller (default "ingress-nginx")
#   controller_label     — optional, label selector for controller pods (default "app.kubernetes.io/name=ingress-nginx")
#   controller_port      — optional, HTTP port of the controller pod (default 80; Traefik/Kong use 8000)
#   expected_status      — optional, expected HTTP status (default 200)
#   curl_image           — optional, curl image for probing
#   timeout              — optional, convergence budget (default "60s")
#   retries              — optional, retries after the initial probe (default 0)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

SCENARIO="$1"; IDX="$2"

NS=$(yq ".asserts[$IDX].namespace" "$SCENARIO")
RELEASE="${RELEASE:-$(yq '.product.release' "$SCENARIO")}"
INGRESS_HOST=$(yq ".asserts[$IDX].ingress_host // \"${RELEASE}.${NS}.svc\"" "$SCENARIO")
INGRESS_NAME=$(yq ".asserts[$IDX].ingress_name // \"${RELEASE}\"" "$SCENARIO")
CTRL_NS=$(yq ".asserts[$IDX].controller_namespace // \"ingress-nginx\"" "$SCENARIO")
CTRL_LABEL=$(yq ".asserts[$IDX].controller_label // \"app.kubernetes.io/name=ingress-nginx\"" "$SCENARIO")
CTRL_PORT=$(yq ".asserts[$IDX].controller_port // 80" "$SCENARIO")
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

# ── SKIP check: platform capability absent ───────────────────────────────
# Ingress is a built-in networking.k8s.io API resource, NOT a CRD.
# Use kubectl api-resources to detect it correctly.
# Capture output to a variable first to avoid SIGPIPE from pipefail+grep -q
# when kubectl produces multi-line output and grep exits early on match.
_api_res=""
_api_res=$(kctl api-resources --api-group=networking.k8s.io 2>/dev/null || true)
if ! echo "$_api_res" | grep -q '^ingresses\b'; then
  echo "SKIP: Ingress platform capability not detected (networking.k8s.io Ingress API resource not available)"
  echo "ASSERTION_RESULT: SKIP"
  echo 'ASSERTION_DETAIL: {"reason":"platform_capability_absent","detail":"networking.k8s.io Ingress API resource not available"}'
  exit 0
fi

# ── Verify Ingress object exists ─────────────────────────────────────────
echo "==> Checking Ingress '${INGRESS_NAME}' in namespace ${NS}"
ingress_rc=0
resource_lookup kctl -n "${NS}" get ingress "${INGRESS_NAME}" || ingress_rc=$?
if [ "$ingress_rc" -eq 2 ]; then
  echo "FAIL: cannot read Ingress '${INGRESS_NAME}' in namespace ${NS} (API error above); not treating it as absent" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi
if [ "$ingress_rc" -ne 0 ]; then
  # An explicit ingress_name is exact: a typo must not silently test another Ingress.
  if [ -n "$(yq ".asserts[$IDX].ingress_name // \"\"" "$SCENARIO")" ]; then
    echo "FAIL: Ingress '${INGRESS_NAME}' named by the scenario not found in namespace ${NS}" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  # Defaulted name: fall back to a release-scoped Ingress; a failed list is a FAIL, not "none".
  if ! INGRESS_JSON=$(release_objects "$NS" "ingress" json); then
    echo "FAIL: live query failed: release_objects ingress -n $NS (cause above)" >&2
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  fi
  INGRESS_LIST=$(printf '%s' "$INGRESS_JSON" | jq -r --arg ns "$NS" '[.items[] | select(.metadata.namespace == $ns) | .metadata.name][0] // ""')
  if [ -n "${INGRESS_LIST}" ]; then
    INGRESS_NAME="$INGRESS_LIST"
    echo "Found release-scoped Ingress: ${INGRESS_NAME}"
  else
    echo "SKIP: no Ingress '${INGRESS_NAME}' or release-scoped Ingress found in namespace ${NS}"
    echo "ASSERTION_RESULT: SKIP"
    echo "{\"reason\":\"object_absent\",\"detail\":\"No Ingress found in namespace '${NS}'\"}" | sed 's/^/ASSERTION_DETAIL: /'
    exit 0
  fi
fi
echo "Ingress '${INGRESS_NAME}' exists"

# ── Find controller pod IP ───────────────────────────────────────────────
echo ""
echo "==> Looking up controller pod in namespace ${CTRL_NS} (label: ${CTRL_LABEL})"

CTRL_POD=""
CTRL_POD=$(kctl -n "${CTRL_NS}" get pod -l "${CTRL_LABEL}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
if [ -z "${CTRL_POD}" ]; then
  echo "FAIL: no controller pod found in namespace ${CTRL_NS} with label '${CTRL_LABEL}'" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

CTRL_IP=""
CTRL_IP=$(kctl -n "${CTRL_NS}" get pod "${CTRL_POD}" -o jsonpath='{.status.podIP}' 2>/dev/null || echo "")
if [ -z "${CTRL_IP}" ]; then
  echo "FAIL: could not resolve pod IP for controller pod '${CTRL_POD}'" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

echo "Controller pod: ${CTRL_POD} (IP: ${CTRL_IP})"

# ── Probe via ingress controller ─────────────────────────────────────────
echo ""
echo "==> Probing through ${CTRL_NS}/${CTRL_POD} with Host: ${INGRESS_HOST}"

PROBE_ATTEMPT=0
PROBE_STARTED=$SECONDS
PROBE_FAILED=false
HTTP_CODE="000"

probe_ingress_settled() {
  local remaining=$((TIMEOUT_SECONDS - (SECONDS - PROBE_STARTED)))
  [ "$remaining" -gt 0 ] || return 1
  PROBE_ATTEMPT=$((PROBE_ATTEMPT + 1))
  local pod_timeout=$(((remaining + 1) / 2))
  local curl_timeout=$((remaining - pod_timeout))
  [ "$curl_timeout" -gt 0 ] || curl_timeout=1
  [ "$curl_timeout" -le 15 ] || curl_timeout=15
  local probe_pod="ct-irt-$$-${RANDOM}-${PROBE_ATTEMPT}"
  local curl_raw=""

  if ! curl_raw=$(kctl --request-timeout="${remaining}s" -n "${NS}" \
    run "$probe_pod" --rm -i --restart=Never --quiet \
    --image="${CURL_IMAGE}" --pod-running-timeout="${pod_timeout}s" -- \
    curl -s -o /dev/null -w '%{http_code}' --max-time "$curl_timeout" \
      -H "Host: ${INGRESS_HOST}" "http://${CTRL_IP}:${CTRL_PORT}/" 2>/dev/null); then
    case "$curl_raw" in
      000|000000) ;;
      *) PROBE_FAILED=true; return 0 ;;
    esac
  fi

  HTTP_CODE=$(printf '%s' "$curl_raw" | grep -oE '[0-9]{3}' | tail -1 || true)
  [ -n "$HTTP_CODE" ] || HTTP_CODE="000"
  echo "Ingress HTTP response (attempt ${PROBE_ATTEMPT}): ${HTTP_CODE}"
  [ "$HTTP_CODE" != "$EXPECTED_STATUS" ] || return 0
  case "$HTTP_CODE" in
    000|404|503) return 1 ;;
    *) return 0 ;;
  esac
}

if ! probe_ingress_settled; then
  remaining=$((TIMEOUT_SECONDS - (SECONDS - PROBE_STARTED)))
  if [ "$RETRIES" -gt 0 ] && [ "$remaining" -gt 0 ]; then
    if ! wait_with_backoff "$((10#$RETRIES - 1))" "$remaining" -- probe_ingress_settled; then
      echo "Ingress did not converge within ${PTIMEOUT} (${PROBE_ATTEMPT} probe attempts)" >&2
    fi
  else
    echo "Ingress did not converge within ${PTIMEOUT} (${PROBE_ATTEMPT} probe attempts)" >&2
  fi
fi
if [ "$PROBE_FAILED" = true ]; then
  echo "FAIL: ingress probe did not complete successfully" >&2
  echo "ASSERTION_RESULT: FAIL"
  exit 1
fi

# ── Evaluate ─────────────────────────────────────────────────────────────
if [ "${HTTP_CODE}" = "${EXPECTED_STATUS}" ]; then
  echo "PASS: Ingress routed traffic successfully (HTTP ${HTTP_CODE})"
  echo "ASSERTION_RESULT: PASS"
  echo "{\"ingress_name\":\"${INGRESS_NAME}\",\"host\":\"${INGRESS_HOST}\",\"http_code\":\"${HTTP_CODE}\",\"controller\":\"${CTRL_POD}\",\"namespace\":\"${NS}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 0
elif [ "${HTTP_CODE}" = "503" ]; then
  echo "FAIL: Ingress exists but returns 503 — no upstream or backend mis-wired" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"backend_unavailable\",\"detail\":\"HTTP 503 from ingress; backend Service may be mis-wired or unhealthy\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
elif [ "${HTTP_CODE}" = "404" ]; then
  echo "FAIL: Ingress exists but returns 404 — default backend, host/route not matched" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"host_not_matched\",\"detail\":\"HTTP 404 from ingress; Host header may not match any Ingress rule\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
else
  echo "FAIL: expected HTTP ${EXPECTED_STATUS}, got ${HTTP_CODE}" >&2
  echo "ASSERTION_RESULT: FAIL"
  echo "{\"reason\":\"http_status_mismatch\",\"detail\":\"Expected ${EXPECTED_STATUS}, got ${HTTP_CODE}\"}" | sed 's/^/ASSERTION_DETAIL: /'
  exit 1
fi
