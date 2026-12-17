#!/usr/bin/env bats
# gateway-routes-traffic.bats — Tests for the L3 behavioral assert
# gateway-routes-traffic. Covers FAIL paths (no Gateway API CRDs;
# Gateway/HTTPRoute present but not serving), and PASS path (traffic flows).

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"
PROJECT_DIR="$REPO_ROOT/examples/sample-product-chart"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/grt-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH:/opt/homebrew/bin:/usr/local/bin"
  export RELEASE="test-release"
  export NAMESPACE="test-ns"
  # helm stub: `get manifest` prints $MANIFEST (empty by default); HELM_FAIL=1 makes it fail.
  export MANIFEST="$TEST_TMPDIR/manifest.yaml"
  : > "$MANIFEST"
  unset HELM_FAIL
  cat > "$STUB_BIN/helm" <<'STUB'
#!/usr/bin/env bash
[ -z "${HELM_FAIL:-}" ] || { echo "Error: release: not found" >&2; exit 1; }
cat "$MANIFEST"
STUB
  chmod +x "$STUB_BIN/helm"
  export WAIT_BACKOFF_SLEEP_CMD=true
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/grt-dummy}" 2>/dev/null || true
}

run_assert() {
  PROJECT_DIR="$PROJECT_DIR" run "$ASSERTS_DIR/gateway-routes-traffic.sh" "$1" "${2:-0}"
}

stub_cmd() {
  local name="$1"
  local content="$2"
  local exit_code="${3:-0}"
  printf '#!/usr/bin/env bash\n%s\nexit %s\n' "$content" "$exit_code" > "$STUB_BIN/$name"
  chmod +x "$STUB_BIN/$name"
}

# ── Basic scenario fixture ───────────────────────────────────────────────
make_scenario() {
  local id="${1:-gateway-test}"
  local gateway_host="${2:-test-release.test-ns.svc}"
  local gateway_class="${3:-envoy}"
  local gateway_name="${4:-test-release-gw}"
  local route_name="${5:-test-release-route}"
  local controller_ns="${6:-envoy-gateway-system}"
  cat <<EOF
id: ${id}
name: Gateway routes traffic test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: gateway-routes-traffic
    namespace: test-ns
    gateway_host: "${gateway_host}"
    gateway_class: "${gateway_class}"
    gateway_name: "${gateway_name}"
    route_name: "${route_name}"
    controller_namespace: "${controller_ns}"
EOF
}

# Healthy control plane; the probe pod answers with the next code in $1
# (last code repeats) and counts its invocations in $GRT_PROBE_STATE.
stub_http_sequence() {
  export GRT_SEQUENCE="$1"
  export GRT_PROBE_STATE="$TEST_TMPDIR/probe-count"
  printf '0\n' > "$GRT_PROBE_STATE"
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get crd"*) exit 0 ;;
  *"get gatewayclass"*) echo "True" ;;
  *"get gateway"*"Programmed"*) echo "True" ;;
  *"get httproute"*) echo "True" ;;
  *"get svc"*"-o jsonpath"*) echo "10.0.0.50" ;;
  *" run "*)
    count=$(cat "$GRT_PROBE_STATE")
    count=$((count + 1))
    printf '%s\n' "$count" > "$GRT_PROBE_STATE"
    read -r -a codes <<< "$GRT_SEQUENCE"
    index=$((count - 1))
    [ "$index" -lt "${#codes[@]}" ] || index=$((${#codes[@]} - 1))
    printf '%s\n' "${codes[$index]}"
    ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"
}

@test "gateway-routes-traffic retries a transient 503 until the route serves 200" {
  stub_http_sequence "503 200"
  local s="$TEST_TMPDIR/grt-retry-pass.yaml"
  make_scenario > "$s"
  printf '    retries: 2\n' >> "$s"
  run_assert "$s"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  [ "$(cat "$GRT_PROBE_STATE")" -ge 2 ]
}

@test "gateway-routes-traffic probes once and FAILs on 503 with retries: 0" {
  stub_http_sequence "503 200"
  local s="$TEST_TMPDIR/grt-retry-zero.yaml"
  make_scenario > "$s"
  printf '    retries: 0\n' >> "$s"
  run_assert "$s"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [ "$(cat "$GRT_PROBE_STATE")" -eq 1 ]
}

@test "gateway-routes-traffic FAILs after exhausting retries on a permanent 503" {
  stub_http_sequence "503"
  local s="$TEST_TMPDIR/grt-retry-exhausted.yaml"
  make_scenario > "$s"
  printf '    retries: 2\n' >> "$s"
  run_assert "$s"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"traffic_not_served"* ]]
  [ "$(cat "$GRT_PROBE_STATE")" -ge 2 ]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: Gateway API CRDs missing (was SKIP; a forgotten CRD install passed)
# ═══════════════════════════════════════════════════════════════════════

@test "gateway-routes-traffic FAILs when no Gateway API CRDs exist" {
  stub_cmd "kubectl" '
case "$*" in
  *"get crd"*) exit 1 ;;
  *) exit 0 ;;
esac'

  local s="$TEST_TMPDIR/grt-fail-nocrd.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"gateway_api_crds_missing"* ]]
  [[ "$output" != *"ASSERTION_RESULT: SKIP"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: GatewayClass not Accepted
# ═══════════════════════════════════════════════════════════════════════

@test "gateway-routes-traffic FAILs when GatewayClass is not Accepted" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get crd"*) exit 0 ;;
  *"get gatewayclass"*) echo "False"; exit 0 ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/grt-fail-gatewayclass.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: Gateway listener not Programmed
# ═══════════════════════════════════════════════════════════════════════

@test "gateway-routes-traffic FAILs when Gateway listener not Programmed" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get crd"*) exit 0 ;;
  *"get gatewayclass"*) echo "True"; exit 0 ;;
  *"get gateway"*"Programmed"*) echo "False"; exit 0 ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/grt-fail-gateway.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: HTTPRoute not Accepted
# ═══════════════════════════════════════════════════════════════════════

@test "gateway-routes-traffic FAILs when HTTPRoute not Accepted" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get crd"*) exit 0 ;;
  *"get gatewayclass"*) echo "True"; exit 0 ;;
  *"get gateway"*"Programmed"*) echo "True"; exit 0 ;;
  *"get httproute"*) echo "False"; exit 0 ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/grt-fail-route.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: Gateway/HTTPRoute present but traffic returns 503
# ═══════════════════════════════════════════════════════════════════════

@test "gateway-routes-traffic FAILs when Gateway/HTTPRoute present but returns 503" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get crd"*) exit 0 ;;
  *"get gatewayclass"*) echo "True"; exit 0 ;;
  *"get gateway"*"Programmed"*) echo "True"; exit 0 ;;
  *"get httproute"*) echo "True"; exit 0 ;;
  *"get svc"*"gateway.envoyproxy.io"*) echo "envoy-gateway-proxy 10.0.0.50"; exit 0 ;;
  *"get svc"*"-o jsonpath"*) echo "10.0.0.50"; exit 0 ;;
  *"run"*) echo "503" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/grt-fail-503.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# PASS: Gateway route serves traffic (HTTP 200)
# ═══════════════════════════════════════════════════════════════════════

@test "gateway-routes-traffic PASSes when Gateway route returns HTTP 200" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get crd"*) exit 0 ;;
  *"get gatewayclass"*) echo "True"; exit 0 ;;
  *"get gateway"*"Programmed"*) echo "True"; exit 0 ;;
  *"get httproute"*) echo "True"; exit 0 ;;
  *"get svc"*"gateway.envoyproxy.io"*) echo "envoy-gateway-proxy 10.0.0.50"; exit 0 ;;
  *"get svc"*"-o jsonpath"*) echo "10.0.0.50"; exit 0 ;;
  *"run"*) echo "200" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/grt-pass.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# PASS: Gateway route serves traffic via product-namespace Service (Istio)
# ═══════════════════════════════════════════════════════════════════════

@test "gateway-routes-traffic finds Service in product namespace (Istio pattern)" {
  # Istio auto-provisions the data-plane Service in the product namespace,
  # labeled with gateway.networking.k8s.io/gateway-name=<gw>.
  # The assert must find it there BEFORE looking in the controller namespace.
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get crd"*) exit 0 ;;
  *"get gatewayclass"*) echo "True"; exit 0 ;;
  *"get gateway"*"Programmed"*) echo "True"; exit 0 ;;
  *"get httproute"*) echo "True"; exit 0 ;;
  # Service lookup in product namespace (test-ns) → found (Istio pattern)
  *"-n test-ns get svc"*"gateway.networking.k8s.io/gateway-name"*) echo "sample-gw-istio 10.0.0.60"; exit 0 ;;
  *"get svc"*"-o jsonpath"*) echo "10.0.0.60"; exit 0 ;;
  *"run"*) echo "200" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/grt-istio-pass.yaml"
  cat > "$s" <<'EOF'
id: gateway-istio-test
name: Istio Gateway API traffic test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: gateway-routes-traffic
    namespace: test-ns
    gateway_host: sample.test.local
    gateway_class: istio
    gateway_name: sample-gw
    route_name: sample-route
    controller_namespace: istio-system
EOF

  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  # Verify the Service was found in the product namespace, not istio-system
  [[ "$output" == *"product namespace"* ]]
}

@test "gateway-routes-traffic FAILs when no Service found in any namespace" {
  # Neither product namespace nor controller namespace has the Service.
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get crd"*) exit 0 ;;
  *"get gatewayclass"*) echo "True"; exit 0 ;;
  *"get gateway"*"Programmed"*) echo "True"; exit 0 ;;
  *"get httproute"*) echo "True"; exit 0 ;;
  *"get svc"*) exit 1 ;;  # No Service found anywhere
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/grt-fail-no-svc.yaml"
  cat > "$s" <<'EOF'
id: gateway-no-svc-test
name: No Service test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: gateway-routes-traffic
    namespace: test-ns
    gateway_host: test.example.com
    gateway_class: istio
    gateway_name: sample-gw
    route_name: sample-route
    controller_namespace: istio-system
EOF

  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# Gateway and HTTPRoute have no app.kubernetes.io/instance label: only the release
# manifest names them. The stub answers `get -f -` with the manifest documents and
# every selector query with an empty list. $GRT_GW_DIRECT is the Programmed status
# of the Gateway that the scenario names (empty: not found, so the fallback runs).
stub_manifest_only_gateway() {
  stub_http_sequence "200"
  mv "$STUB_BIN/kubectl" "$STUB_BIN/kubectl-base"
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get gatewayclass"*) echo "True" ;;
  *"get -f"*) jq -sc '{apiVersion: "v1", kind: "List", items: .}' ;;
  *"get gateway"*"-o json"|*"get httproute"*"-o json") echo '{"apiVersion":"v1","kind":"List","items":[]}' ;;
  *"get gateway test-release-gw"*"Programmed"*) echo "${GRT_GW_DIRECT:-}" ;;
  *"get gateway istio-edge"*"Programmed"*|*"get gateway api-edge"*"Programmed"*) echo "True" ;;
  *"get httproute web-route"*) echo "True" ;;
  *"get gateway"*|*"get httproute"*) : ;;
  *) exec "$(dirname "$0")/kubectl-base" "$@" ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"
}

@test "gateway-routes-traffic finds the Gateway and HTTPRoute that only the release manifest names" {
  stub_manifest_only_gateway
  # The Istio Gateway comes first: only the Gateway API one may be used.
  cat > "$MANIFEST" <<'EOF'
---
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: istio-edge
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: api-edge
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: web-route
EOF
  local s="$TEST_TMPDIR/grt-manifest-only.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"Found release-scoped Gateway: api-edge"* ]]
  [[ "$output" == *"Found release-scoped HTTPRoute: web-route"* ]]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

@test "gateway-routes-traffic does not use an Istio Gateway of the release manifest" {
  stub_manifest_only_gateway
  cat > "$MANIFEST" <<'EOF'
---
apiVersion: networking.istio.io/v1
kind: Gateway
metadata:
  name: istio-edge
EOF
  local s="$TEST_TMPDIR/grt-istio-gateway.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"gateway_not_programmed"* ]]
  [[ "$output" != *"Found release-scoped Gateway"* ]]
}

@test "gateway-routes-traffic FAILs with the cause when helm cannot read the manifest (Gateway)" {
  stub_manifest_only_gateway
  export HELM_FAIL=1
  local s="$TEST_TMPDIR/grt-helm-fail-gw.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"helm get manifest test-release -n test-ns failed"* ]]
  [[ "$output" == *"live query failed: release_objects gateway -n test-ns"* ]]
}

@test "gateway-routes-traffic FAILs with the cause when helm cannot read the manifest (HTTPRoute)" {
  stub_manifest_only_gateway
  export GRT_GW_DIRECT=True HELM_FAIL=1
  local s="$TEST_TMPDIR/grt-helm-fail-route.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"live query failed: release_objects httproute -n test-ns"* ]]
}
