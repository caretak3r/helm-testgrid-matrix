#!/usr/bin/env bash
# Grafana dashboard sidecar live probe (L3).
# Proves: the Grafana pod runs the grafana-sc-dashboard sidecar; the product
#         ships exactly one ConfigMap with the sidecar label and the expected
#         dashboard uid; the Grafana HTTP API, authenticated with the admin
#         Secret, returns that uid with the expected title and folder as a
#         provisioned dashboard; the API rejects an unauthenticated request
#         (401) and returns 404 for an unknown uid.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, ARTIFACTS_DIR
# Optional: GRAFANA_NAMESPACE, GRAFANA_RELEASE, GRAFANA_DASHBOARD_UID,
#           GRAFANA_DASHBOARD_TITLE, GRAFANA_DASHBOARD_FOLDER,
#           GRAFANA_DASHBOARD_LABEL, GRAFANA_DASHBOARD_LABEL_VALUE,
#           GRAFANA_SYNC_TIMEOUT (seconds)
# The admin credentials stay in shell variables and a 0600 curl config file in
# a private temp dir. They are never printed or passed on a command line.
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
GNS="${GRAFANA_NAMESPACE:-grafana}"
GREL="${GRAFANA_RELEASE:-grafana}"
DASH_UID="${GRAFANA_DASHBOARD_UID:-htm-sample-product-overview}"
DASH_TITLE="${GRAFANA_DASHBOARD_TITLE:-Sample Product Overview}"
DASH_FOLDER="${GRAFANA_DASHBOARD_FOLDER:-Sample Product}"
LABEL="${GRAFANA_DASHBOARD_LABEL:-grafana_dashboard}"
LABEL_VALUE="${GRAFANA_DASHBOARD_LABEL_VALUE:-1}"
SYNC_TIMEOUT="${GRAFANA_SYNC_TIMEOUT:-180}"
SIDECAR_CONTAINER="grafana-sc-dashboard"

KUBE_ARGS=()
if [ -n "${KUBE_CONTEXT:-}" ]; then
  KUBE_ARGS=(--context "$KUBE_CONTEXT")
fi
kctl() { kubectl "${KUBE_ARGS[@]}" "$@"; }

PRIVATE_DIR=""
PF_PID=""
cleanup() {
  local status=$?
  if [ -n "$PF_PID" ]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
    PF_PID=""
  fi
  if [ -n "$PRIVATE_DIR" ]; then
    rm -rf "$PRIVATE_DIR"
  fi
  return "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() { echo "FAIL: $*" >&2; exit 1; }

if [ -z "${ARTIFACTS_DIR:-}" ] || [ ! -d "$ARTIFACTS_DIR" ]; then
  fail "ARTIFACTS_DIR for the current scenario invocation is unavailable"
fi
PROOF_DIR="$ARTIFACTS_DIR/grafana-proof"
mkdir -p "$PROOF_DIR"
PRIVATE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/grafana-probe.XXXXXX")
chmod 700 "$PRIVATE_DIR"

# ── 1. Grafana pod runs the dashboard sidecar ─────────────────────
echo "==> Grafana pod in ns/${GNS} runs Ready grafana + ${SIDECAR_CONTAINER} containers"
PODS_JSON=$(kctl -n "$GNS" get pods \
  -l "app.kubernetes.io/name=grafana,app.kubernetes.io/instance=${GREL}" -o json) \
  || fail "could not list Grafana pods in ns/${GNS}"
READY_PODS=$(printf '%s' "$PODS_JSON" | jq -r --arg sc "$SIDECAR_CONTAINER" '
  [.items[]? | select(.status.phase == "Running")
   | select([.status.containerStatuses[]? | select(.name == "grafana" and .ready == true)] | length == 1)
   | select([.status.containerStatuses[]? | select(.name == $sc and .ready == true)] | length == 1)
   | .metadata.name] | join(" ")')
[ -n "$READY_PODS" ] || fail "no Running Grafana pod with Ready grafana and ${SIDECAR_CONTAINER} containers in ns/${GNS}"
SIDECAR_LABEL=$(printf '%s' "$PODS_JSON" | jq -r --arg sc "$SIDECAR_CONTAINER" '
  [.items[0].spec.containers[]? | select(.name == $sc) | .env[]? | select(.name == "LABEL") | .value][0] // empty')
[ "$SIDECAR_LABEL" = "$LABEL" ] \
  || fail "${SIDECAR_CONTAINER} watches label '${SIDECAR_LABEL:-unset}', expected '${LABEL}'"
echo "  ✓ pods: ${READY_PODS}; sidecar watches label ${LABEL}"

# ── 2. Product ships exactly one labelled dashboard ConfigMap ─────
echo "==> Product ConfigMap in ns/${NS} labelled ${LABEL}=${LABEL_VALUE} carries uid ${DASH_UID}"
CM_JSON=$(kctl -n "$NS" get configmaps \
  -l "${LABEL}=${LABEL_VALUE},app.kubernetes.io/instance=${RELEASE}" -o json) \
  || fail "could not list ConfigMaps in ns/${NS}"
CM_COUNT=$(printf '%s' "$CM_JSON" | jq '[.items[]?] | length')
[ "$CM_COUNT" -eq 1 ] || fail "expected exactly 1 dashboard ConfigMap for release ${RELEASE}, found ${CM_COUNT}"
CM_NAME=$(printf '%s' "$CM_JSON" | jq -r '.items[0].metadata.name')
CM_UIDS=$(printf '%s' "$CM_JSON" | jq -r '
  [.items[0].data // {} | to_entries[] | select(.key | endswith(".json"))
   | .value | (fromjson? // {}) | .uid // empty] | join(" ")')
[ "$CM_UIDS" = "$DASH_UID" ] \
  || fail "ConfigMap ${CM_NAME} dashboard uid(s) '${CM_UIDS:-none}', expected exactly '${DASH_UID}'"
printf '%s' "$CM_JSON" | jq '.items[0] | {name: .metadata.name, labels: .metadata.labels, annotations: .metadata.annotations, keys: (.data // {} | keys)}' \
  > "$PROOF_DIR/product-configmap.json"
echo "  ✓ ConfigMap ${CM_NAME} carries uid ${DASH_UID}"

# ── 3. Admin credentials from the chart Secret (never printed) ────
echo "==> Reading Grafana admin credentials from Secret ${GNS}/${GREL}"
SECRET_JSON=$(kctl -n "$GNS" get secret "$GREL" -o json 2>/dev/null) \
  || fail "admin Secret ${GNS}/${GREL} not found"
ADMIN_USER=$(printf '%s' "$SECRET_JSON" | jq -r '.data["admin-user"] // empty' | base64 -d 2>/dev/null || true)
ADMIN_PASSWORD=$(printf '%s' "$SECRET_JSON" | jq -r '.data["admin-password"] // empty' | base64 -d 2>/dev/null || true)
unset SECRET_JSON
if [ -z "$ADMIN_USER" ] || [ -z "$ADMIN_PASSWORD" ]; then
  fail "Secret ${GNS}/${GREL} lacks admin-user or admin-password"
fi
CURL_AUTH="$PRIVATE_DIR/curl-auth.conf"
(
  umask 077
  esc_user=${ADMIN_USER//\\/\\\\}; esc_user=${esc_user//\"/\\\"}
  esc_pass=${ADMIN_PASSWORD//\\/\\\\}; esc_pass=${esc_pass//\"/\\\"}
  printf 'user = "%s:%s"\n' "$esc_user" "$esc_pass" > "$CURL_AUTH"
)
unset ADMIN_PASSWORD
echo "  ✓ credentials loaded (values withheld)"

# ── 4. Port-forward to the Grafana Service ────────────────────────
PF_LOG="$PROOF_DIR/port-forward.log"
: > "$PF_LOG"
kubectl "${KUBE_ARGS[@]}" -n "$GNS" port-forward --address 127.0.0.1 \
  "svc/${GREL}" :80 > "$PF_LOG" 2>&1 &
PF_PID=$!
LOCAL_PORT=""
for _ in $(seq 1 100); do
  kill -0 "$PF_PID" 2>/dev/null || { cat "$PF_LOG" >&2; fail "port-forward to svc/${GREL} exited early"; }
  LOCAL_PORT=$(awk '$1 == "Forwarding" && $2 == "from" && $5 == "3000" {
    n = split($3, parts, ":"); print parts[n]; exit }' "$PF_LOG")
  [ -n "$LOCAL_PORT" ] && break
  sleep 0.1
done
[ -n "$LOCAL_PORT" ] || { cat "$PF_LOG" >&2; fail "port-forward to svc/${GREL} not ready within 10s"; }
BASE="http://127.0.0.1:${LOCAL_PORT}"

# http_get <outfile> <path> [auth]  → prints HTTP status code
http_get() {
  local out="$1" path="$2" auth="${3:-}"
  local args=(-sS -o "$out" -w '%{http_code}' --max-time 10)
  [ "$auth" = "auth" ] && args+=(-K "$CURL_AUTH")
  curl "${args[@]}" "${BASE}${path}" 2>/dev/null || echo "000"
}

echo "==> Waiting for Grafana /api/health"
HEALTH_CODE=000
for _ in $(seq 1 30); do
  HEALTH_CODE=$(http_get "$PROOF_DIR/health.json" /api/health)
  [ "$HEALTH_CODE" = "200" ] && break
  sleep 2
done
[ "$HEALTH_CODE" = "200" ] || fail "Grafana /api/health returned ${HEALTH_CODE}"
echo "  ✓ /api/health 200"

# ── 5. Auth is enforced and the credentials are valid ─────────────
echo "==> Unauthenticated dashboard lookup must be rejected"
UNAUTH_CODE=$(http_get "$PRIVATE_DIR/unauth.json" "/api/dashboards/uid/${DASH_UID}")
[ "$UNAUTH_CODE" = "401" ] || fail "unauthenticated GET /api/dashboards/uid/${DASH_UID} returned ${UNAUTH_CODE}, expected 401"
echo "  ✓ unauthenticated request → 401"

USER_CODE=$(http_get "$PRIVATE_DIR/user.json" /api/user auth)
[ "$USER_CODE" = "200" ] || fail "authenticated GET /api/user returned ${USER_CODE}, expected 200"
USER_LOGIN=$(jq -r '.login // empty' "$PRIVATE_DIR/user.json" 2>/dev/null || true)
[ "$USER_LOGIN" = "$ADMIN_USER" ] || fail "/api/user login does not match the admin Secret's admin-user"
echo "  ✓ admin Secret credentials authenticate"

# ── 6. Sidecar-provisioned dashboard is served with exact uid/title/folder
echo "==> Waiting up to ${SYNC_TIMEOUT}s for dashboard uid ${DASH_UID}"
DASH_FILE="$PROOF_DIR/dashboard.json"
DASH_CODE=000
DEADLINE=$((SECONDS + SYNC_TIMEOUT))
while :; do
  DASH_CODE=$(http_get "$DASH_FILE" "/api/dashboards/uid/${DASH_UID}" auth)
  [ "$DASH_CODE" = "200" ] && break
  [ "$SECONDS" -lt "$DEADLINE" ] || break
  sleep 5
done
[ "$DASH_CODE" = "200" ] || fail "GET /api/dashboards/uid/${DASH_UID} returned ${DASH_CODE} after ${SYNC_TIMEOUT}s"
GOT_UID=$(jq -r '.dashboard.uid // empty' "$DASH_FILE")
GOT_TITLE=$(jq -r '.dashboard.title // empty' "$DASH_FILE")
GOT_FOLDER=$(jq -r '.meta.folderTitle // empty' "$DASH_FILE")
GOT_PROVISIONED=$(jq -r '.meta.provisioned // false' "$DASH_FILE")
[ "$GOT_UID" = "$DASH_UID" ] || fail "dashboard uid '${GOT_UID}', expected '${DASH_UID}'"
[ "$GOT_TITLE" = "$DASH_TITLE" ] || fail "dashboard title '${GOT_TITLE}', expected '${DASH_TITLE}'"
[ "$GOT_FOLDER" = "$DASH_FOLDER" ] || fail "dashboard folder '${GOT_FOLDER}', expected '${DASH_FOLDER}'"
[ "$GOT_PROVISIONED" = "true" ] || fail "dashboard ${DASH_UID} is not provisioned (meta.provisioned=${GOT_PROVISIONED}); sidecar did not load it"
echo "  ✓ uid=${GOT_UID} title='${GOT_TITLE}' folder='${GOT_FOLDER}' provisioned=true"

# ── 7. Negative control: an unknown uid is 404 ───────────────────
MISSING_UID="htm-absent-$$-${RANDOM}"
MISSING_CODE=$(http_get "$PRIVATE_DIR/missing.json" "/api/dashboards/uid/${MISSING_UID}" auth)
[ "$MISSING_CODE" = "404" ] || fail "GET /api/dashboards/uid/${MISSING_UID} returned ${MISSING_CODE}, expected 404"
echo "  ✓ unknown uid → 404"

cat > "$PROOF_DIR/summary.txt" <<EOF
grafana_pods=${READY_PODS}
sidecar_label=${SIDECAR_LABEL}
product_configmap=${NS}/${CM_NAME}
unauthenticated_status=${UNAUTH_CODE}
dashboard_status=${DASH_CODE}
dashboard_uid=${GOT_UID}
dashboard_title=${GOT_TITLE}
dashboard_folder=${GOT_FOLDER}
dashboard_provisioned=${GOT_PROVISIONED}
unknown_uid_status=${MISSING_CODE}
EOF
echo "PASS: Grafana serves sidecar-provisioned dashboard ${DASH_UID} ('${DASH_TITLE}') from ${NS}/${CM_NAME}"
