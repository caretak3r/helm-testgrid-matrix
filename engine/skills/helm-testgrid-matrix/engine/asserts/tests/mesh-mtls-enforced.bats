#!/usr/bin/env bats
# mesh-mtls-enforced.bats — Tests for the L3 behavioral assert
# mesh-mtls-enforced. Covers FAIL paths (STRICT policy present but
# plaintext still succeeds), SKIP (no mesh platform), and PASS paths.
#
# Non-live tests use stubbed kubectl to control CRD presence, service
# resolution, and in-cluster probe results.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"
PROJECT_DIR="$REPO_ROOT/examples/sample-product-chart"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/mme-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB_BIN/sleep"
  chmod +x "$STUB_BIN/sleep"
  # Preserve access to real yq and other tools by keeping original PATH dirs
  export PATH="$STUB_BIN:$PATH:/opt/homebrew/bin:/usr/local/bin"
  export RELEASE="test-release"
  export NAMESPACE="test-ns"
  unset MME_FAIL_AT MME_NONMESH_RESULT MME_MESH_RESULT MME_NONMESH_CONTAINERS
  # Default: a release with an empty manifest. A test that needs another manifest or a helm
  # failure rewrites this stub.
  stub_cmd "helm" 'true' 0
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/mme-dummy}" 2>/dev/null || true
}

run_assert() {
  PROJECT_DIR="$PROJECT_DIR" run "$ASSERTS_DIR/mesh-mtls-enforced.sh" "$1" "${2:-0}"
}

# Helper: create a stub script that echoes content and exits with given code
stub_cmd() {
  local name="$1"
  local output="$2"
  local exit_code="${3:-0}"
  printf '#!/usr/bin/env bash\n%s\nexit %s\n' "$output" "$exit_code" > "$STUB_BIN/$name"
  chmod +x "$STUB_BIN/$name"
}

stub_successful_istio_with_telemetry() {
  export MME_STATS_OUTPUT="$1"
  export MME_LISTENERS_OUTPUT="${2:-}"
  export MME_STATS_REPEAT="${3:-0}"
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"pilot-agent request GET stats"*)
    if [ "${MME_STATS_REPEAT:-0}" -gt 0 ]; then
      i=1
      while [ "$i" -le "$MME_STATS_REPEAT" ]; do
        printf 'ssl.handshake_%s: %s\n' "$i" "$i"
        i=$((i + 1))
      done
    else
      printf '%s\n' "${MME_STATS_OUTPUT:-}"
    fi
    ;;
  *"pilot-agent request GET listeners"*)
    printf '%s\n' "${MME_LISTENERS_OUTPUT:-}"
    ;;
  *"exec ct-mme-nonmesh"*)
    echo "curl_exit=56 http_code=000"
    ;;
  *"exec ct-mme-mesh"*)
    echo "curl_exit=0 http_code=200"
    ;;
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"STRICT"}}}]}'
    ;;
  *"get pod ct-mme-mesh"*"spec.containers"*)
    echo "ct-mme-mesh"
    ;;
  *"get pod ct-mme-mesh"*"spec.initContainers"*)
    echo "istio-proxy"
    ;;
  *"get crd"*)
    exit 0
    ;;
  *"get svc test-release"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"
}

stub_successful_linkerd_with_telemetry() {
  export MME_LINKERD_METRIC="$1"
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"curl -s http://localhost:4191/metrics"*)
    printf '%s\n' "$MME_LINKERD_METRIC"
    ;;
  *"exec ct-mme-nonmesh"*)
    echo "curl_exit=56 http_code=000"
    ;;
  *"exec ct-mme-mesh"*)
    echo "curl_exit=0 http_code=200"
    ;;
  *"get pod ct-mme-mesh"*"spec.containers"*)
    echo "ct-mme-mesh"
    ;;
  *"get pod ct-mme-mesh"*"spec.initContainers"*)
    echo "linkerd-proxy"
    ;;
  *"get servers -o name"*)
    echo "server.policy.linkerd.io/test"
    ;;
  *"get svc test-release"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"
}

stub_boundary_istio() {
  export MME_KUBECTL_LOG="$TEST_TMPDIR/kubectl.log"
  : > "$MME_KUBECTL_LOG"
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MME_KUBECTL_LOG"
case "$*" in
  *"create namespace "*)
    [ "${MME_FAIL_AT:-}" = "namespace-create" ] && exit 1
    :
    ;;
  *"run ct-mme-nonmesh-"*)
    [ "${MME_FAIL_AT:-}" = "nonmesh-create" ] && exit 1
    :
    ;;
  *"wait pod ct-mme-nonmesh-"*)
    [ "${MME_FAIL_AT:-}" = "nonmesh-ready" ] && exit 1
    :
    ;;
  *"get pod ct-mme-nonmesh-"*)
    printf '%s\n' "${MME_NONMESH_CONTAINERS:-probe}"
    ;;
  *"exec ct-mme-nonmesh-"*)
    [ "${MME_FAIL_AT:-}" = "nonmesh-exec" ] && exit 1
    printf '%s\n' "${MME_NONMESH_RESULT:-curl_exit=56 http_code=000}"
    ;;
  *"run ct-mme-mesh-"*)
    [ "${MME_FAIL_AT:-}" = "mesh-create" ] && exit 1
    :
    ;;
  *"wait pod ct-mme-mesh-"*)
    [ "${MME_FAIL_AT:-}" = "mesh-ready" ] && exit 1
    :
    ;;
  *"get pod ct-mme-mesh-"*"spec.containers"*)
    echo "probe"
    ;;
  *"get pod ct-mme-mesh-"*"spec.initContainers"*)
    echo "istio-proxy"
    ;;
  *"pilot-agent request GET stats"*)
    echo "ssl.handshake: 1"
    ;;
  *"exec ct-mme-mesh-"*)
    [ "${MME_FAIL_AT:-}" = "mesh-exec" ] && exit 1
    printf '%s\n' "${MME_MESH_RESULT:-curl_exit=0 http_code=200}"
    ;;
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"STRICT"}}}]}'
    ;;
  *"get svc test-release"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"
}

# ── Basic scenario fixture ───────────────────────────────────────────────
make_scenario() {
  local id="${1:-mme-test}"
  local port="${2:-80}"
  local mesh_type="${3:-istio}"
  cat <<EOF
id: ${id}
name: MME test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: mesh-mtls-enforced
    namespace: test-ns
    port: ${port}
    mesh_type: "${mesh_type}"
EOF
}

# ═══════════════════════════════════════════════════════════════════════
# SKIP: platform capability absent
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced SKIPs when no Istio PeerAuthentication CRD exists" {
  # Stub kubectl: CRD check fails, then no CRD found → SKIP
  stub_cmd "kubectl" 'exit 1' 1

  local s="$TEST_TMPDIR/mme-skip-nocrd.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: SKIP"* ]]
  [[ "$output" == *"platform_capability_absent"* ]]
}

@test "mesh-mtls-enforced SKIPs non-failing (exit 0)" {
  stub_cmd "kubectl" 'exit 1' 1

  local s="$TEST_TMPDIR/mme-skip-exit.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
}

@test "mesh-mtls-enforced SKIPs when Linkerd Server CRD absent" {
  # Stub kubectl: no linkerd CRD → SKIP
  stub_cmd "kubectl" 'exit 1' 1

  local s="$TEST_TMPDIR/mme-skip-linkerd.yaml"
  cat > "$s" <<'EOF'
id: mme-skip-linkerd
name: MME Linkerd skip
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: mesh-mtls-enforced
    namespace: test-ns
    port: 80
    mesh_type: "linkerd"
EOF
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: SKIP"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: STRICT policy present but plaintext still succeeds
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced FAILs when plaintext non-mesh probe returns 200 under STRICT" {
  # Stub kubectl: CRD exists, STRICT PeerAuthentication exists, svc resolves,
  # non-mesh exec returns 200 (bad), mesh exec returns 200 — the plaintext
  # 200 must be caught as FAIL. sidecar injection check returns 2 containers.
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
# Pattern: if the command contains 'exec ct-mme-nonmesh', respond with 200 (plaintext succeeds!)
# if it contains 'exec ct-mme-mesh', respond with 200 for probe and sidecar stats
# For CRD, PeerAuthentication, svc, ns, pod create/wait: succeed
case "$*" in
  *"exec ct-mme-nonmesh"*)
    echo "curl_exit=0 http_code=200"
    exit 0
    ;;
  *"exec ct-mme-mesh"*)
    echo "curl_exit=0 http_code=200"
    exit 0
    ;;
  *"pilot-agent request GET stats"*)
    echo "ssl.handshake: 42"
    exit 0
    ;;
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"STRICT"}}}]}'
    exit 0
    ;;
  *"get pod ct-mme-mesh-"*"-o jsonpath"*)
    echo "ct-mme-mesh istio-proxy"
    exit 0
    ;;
  *"get crd"*)
    exit 0
    ;;
  *"get svc test-release"*)
    echo "10.0.0.1"
    exit 0
    ;;
  *"get svc -l"*)
    echo ""
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-fail-plaintext.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]] || [[ "$output" == *"plaintext still succeeds"* ]] || [[ "$output" == *"FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# PASS: both directions work (plaintext rejected, mesh succeeds)
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced PASSes when plaintext rejected and mesh probe succeeds" {
  # Stub kubectl: CRD exists, STRICT PeerAuthentication exists, svc resolves,
  # non-mesh exec reports a receive reset with HTTP 000, mesh exec reports 200,
  # sidecar injection is confirmed, and Envoy stats show SSL handshakes.
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"exec ct-mme-nonmesh"*)
    echo "curl_exit=56 http_code=000"
    exit 0
    ;;
  *"exec ct-mme-mesh"*)
    # Mesh probe returns 200
    echo "curl_exit=0 http_code=200"
    exit 0
    ;;
  *"pilot-agent request GET stats"*)
    echo "ssl.handshake: 42"
    echo "ssl.handshake_total: 128"
    exit 0
    ;;
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"STRICT"}}}]}'
    exit 0
    ;;
  *"get pod ct-mme-mesh-"*"-o jsonpath"*)
    echo "ct-mme-mesh istio-proxy"
    exit 0
    ;;
  *"get crd"*)
    exit 0
    ;;
  *"get svc test-release"*)
    echo "10.0.0.1"
    exit 0
    ;;
  *"get svc -l"*)
    echo ""
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-pass.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  [[ "$output" == *"REJECTED"* ]]
  [[ "$output" == *"auto-upgraded mTLS"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# Probe ownership and fail-closed boundaries
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced leaves a pre-existing configured namespace and pods untouched" {
  stub_boundary_istio
  export MME_FAIL_AT="namespace-create"

  local s="$TEST_TMPDIR/mme-existing-control.yaml"
  make_scenario > "$s"
  printf '    control_namespace: "shared-control"\n' >> "$s"
  run_assert "$s"

  [ "$status" -ne 0 ]
  [[ "$output" == *"must be newly created"* ]]
  grep -q '^create namespace shared-control$' "$MME_KUBECTL_LOG"
  local namespace_delete_count pod_delete_count
  namespace_delete_count=$(awk '/^delete namespace shared-control/ { count++ } END { print count + 0 }' "$MME_KUBECTL_LOG")
  pod_delete_count=$(awk '/delete pod/ { count++ } END { print count + 0 }' "$MME_KUBECTL_LOG")
  [ "$namespace_delete_count" -eq 0 ]
  [ "$pod_delete_count" -eq 0 ]
}

@test "mesh-mtls-enforced uses unique resources and never touches fixed-name pods" {
  stub_boundary_istio

  local s="$TEST_TMPDIR/mme-unique-resources.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ "$status" -eq 0 ]
  run_assert "$s"
  [ "$status" -eq 0 ]

  local fixed_name_count namespaces pods
  namespaces=$(awk '$1 == "create" && $2 == "namespace" { print $3 }' "$MME_KUBECTL_LOG")
  [ "$(printf '%s\n' "$namespaces" | sed '/^$/d' | wc -l | tr -d ' ')" -eq 2 ]
  [ "$(printf '%s\n' "$namespaces" | sed '/^$/d' | sort -u | wc -l | tr -d ' ')" -eq 2 ]

  pods=$(awk '{ for (i = 1; i <= NF; i++) if ($i == "run" && $(i + 1) ~ /^ct-mme-(nonmesh|mesh)-/) print $(i + 1) }' "$MME_KUBECTL_LOG")
  [ "$(printf '%s\n' "$pods" | sed '/^$/d' | wc -l | tr -d ' ')" -eq 4 ]
  [ "$(printf '%s\n' "$pods" | sed '/^$/d' | sort -u | wc -l | tr -d ' ')" -eq 4 ]
  fixed_name_count=$(awk '/(run|delete pod) ct-mme-(nonmesh|mesh)( |$)/ { count++ } END { print count + 0 }' "$MME_KUBECTL_LOG")
  [ "$fixed_name_count" -eq 0 ]
}

@test "mesh-mtls-enforced fails closed on non-mesh create Ready and exec errors" {
  local failure namespace_delete_count pod_delete_count s="$TEST_TMPDIR/mme-probe-error.yaml"
  make_scenario > "$s"

  for failure in nonmesh-create nonmesh-ready nonmesh-exec; do
    stub_boundary_istio
    export MME_FAIL_AT="$failure"
    run_assert "$s"

    [ "$status" -ne 0 ]
    [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
    [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
    namespace_delete_count=$(awk '/delete namespace ct-mme-control-/ { count++ } END { print count + 0 }' "$MME_KUBECTL_LOG")
    pod_delete_count=$(awk '/delete pod ct-mme-nonmesh-/ { count++ } END { print count + 0 }' "$MME_KUBECTL_LOG")
    [ "$namespace_delete_count" -eq 1 ]
    if [ "$failure" = "nonmesh-create" ]; then
      [ "$pod_delete_count" -eq 0 ]
    else
      [ "$pod_delete_count" -eq 1 ]
    fi
  done
}

@test "mesh-mtls-enforced rejects a mesh-injected control probe" {
  stub_boundary_istio
  export MME_NONMESH_CONTAINERS="probe istio-proxy"

  local s="$TEST_TMPDIR/mme-injected-control.yaml"
  make_scenario > "$s"
  run_assert "$s"

  [ "$status" -ne 0 ]
  [[ "$output" == *"control probe pod was mesh-injected"* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
}

@test "mesh-mtls-enforced rejects an application 404 as mTLS evidence" {
  stub_boundary_istio
  export MME_NONMESH_RESULT="curl_exit=0 http_code=404"

  local s="$TEST_TMPDIR/mme-application-404.yaml"
  make_scenario > "$s"
  run_assert "$s"

  [ "$status" -ne 0 ]
  [[ "$output" == *"reached the HTTP application (HTTP 404)"* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
}

@test "mesh-mtls-enforced accepts a receive reset with HTTP 000 as transport rejection" {
  stub_boundary_istio
  export MME_NONMESH_RESULT="curl_exit=56 http_code=000"

  local s="$TEST_TMPDIR/mme-transport-reset.yaml"
  make_scenario > "$s"
  run_assert "$s"

  [ "$status" -eq 0 ]
  [[ "$output" == *"curl exit 56, HTTP code 000"* ]]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  [ "$(grep -c 'http://10[.]0[.]0[.]1:80/' "$MME_KUBECTL_LOG")" -eq 2 ]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: no Service found
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced FAILs when no release-scoped Service exists" {
  # Stub kubectl: CRD exists, STRICT PeerAuthentication exists but no service
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"STRICT"}}}]}'
    exit 0
    ;;
  *"get crd"*)
    exit 0
    ;;
  *"get svc"*)
    echo ""
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-fail-nosvc.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"no release-scoped Service"* ]] || [[ "$output" == *"FAIL"* ]]
}

# Wrap the boundary kubectl stub for a release whose only Service (web-svc) has no instance
# label: the name lookup and the selector lookup find nothing, the manifest object is live.
stub_istio_unlabelled_service() {
  stub_boundary_istio
  mv "$STUB_BIN/kubectl" "$STUB_BIN/kubectl.base"
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get svc test-release"*) ;;
  *"get svc web-svc"*) echo "10.0.0.9" ;;
  *"get service"*"-l"*) echo '{"apiVersion":"v1","kind":"List","items":[]}' ;;
  *"get -f -"*)
    cat > /dev/null
    echo '{"apiVersion":"v1","kind":"Service","metadata":{"name":"web-svc","namespace":"test-ns"}}'
    ;;
  *) exec "$(dirname "$0")/kubectl.base" "$@" ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"
}

@test "mesh-mtls-enforced finds a Service of the release that has no instance label" {
  stub_istio_unlabelled_service
  stub_cmd "helm" 'printf "%s\n" "apiVersion: v1" "kind: Service" "metadata:" "  name: web-svc"' 0

  local s="$TEST_TMPDIR/mme-unlabelled-svc.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Product Service: web-svc.test-ns.svc.cluster.local (ClusterIP: 10.0.0.9:80)"* ]]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

@test "mesh-mtls-enforced FAILs and names the cause when the release manifest cannot be read" {
  stub_istio_unlabelled_service
  stub_cmd "helm" 'echo "Error: release: not found" >&2' 1

  local s="$TEST_TMPDIR/mme-helm-fails.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ "$status" -ne 0 ]
  [[ "$output" == *"release_manifest: helm get manifest test-release"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects service -n test-ns"* ]]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" != *"Product Service:"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: unsupported mesh_type
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced FAILs on unsupported mesh_type" {
  # Stub kubectl: CRD check succeeds
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
exit 0
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-fail-badtype.yaml"
  cat > "$s" <<'EOF'
id: mme-badtype
name: MME bad type
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: mesh-mtls-enforced
    namespace: test-ns
    port: 80
    mesh_type: "consul"
EOF
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"unsupported mesh_type"* ]] || [[ "$output" == *"FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# ASSERTION_RESULT + depth metadata
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced emits ASSERTION_RESULT line on PASS" {
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"exec ct-mme-nonmesh"*)
    echo "curl_exit=56 http_code=000"
    exit 0
    ;;
  *"exec ct-mme-mesh"*)
    echo "curl_exit=0 http_code=200"
    exit 0
    ;;
  *"pilot-agent request GET stats"*)
    echo "ssl.handshake: 42"
    exit 0
    ;;
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"STRICT"}}}]}'
    exit 0
    ;;
  *"get pod ct-mme-mesh-"*"-o jsonpath"*)
    echo "ct-mme-mesh istio-proxy"
    exit 0
    ;;
  *"get crd"*)
    exit 0
    ;;
  *"get svc test-release"*)
    echo "10.0.0.1"
    exit 0
    ;;
  *"get svc -l"*)
    echo ""
    exit 0
    ;;
  *) exit 0 ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-ar-pass.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

@test "mesh-mtls-enforced emits ASSERTION_RESULT line on FAIL" {
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"exec ct-mme-nonmesh"*)
    echo "curl_exit=0 http_code=200"
    exit 0
    ;;
  *"exec ct-mme-mesh"*)
    echo "curl_exit=0 http_code=200"
    exit 0
    ;;
  *"pilot-agent request GET stats"*)
    echo "ssl.handshake: 0"
    exit 0
    ;;
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"STRICT"}}}]}'
    exit 0
    ;;
  *"get pod ct-mme-mesh-"*"-o jsonpath"*)
    echo "ct-mme-mesh istio-proxy"
    exit 0
    ;;
  *"get crd"*)
    exit 0
    ;;
  *"get svc test-release"*)
    echo "10.0.0.1"
    exit 0
    ;;
  *"get svc -l"*)
    echo ""
    exit 0
    ;;
  *) exit 0 ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-ar-fail.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: CRD exists but no STRICT PeerAuthentication policy
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced FAILs when Istio CRD exists but no STRICT PeerAuthentication" {
  # Stub kubectl: CRD exists, but PeerAuthentication has PERMISSIVE mode, not STRICT
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"PERMISSIVE"}}}]}'
    exit 0
    ;;
  *"get crd"*)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-fail-nostrict.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"no STRICT"* ]] || [[ "$output" == *"FAIL"* ]]
}

@test "mesh-mtls-enforced FAILs when Istio CRD exists but no PeerAuthentication at all" {
  # Stub kubectl: CRD exists, but no PeerAuthentication resources present
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get peerauthentication"*)
    echo '{"items":[]}'
    exit 0
    ;;
  *"get crd"*)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-fail-nopa.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"no STRICT"* ]] || [[ "$output" == *"FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: sidecar not injected into in-mesh probe pod
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced FAILs when in-mesh probe has no sidecar (only 1 container)" {
  # Stub: CRD exists, STRICT PeerAuthentication exists, non-mesh blocked,
  # mesh probe succeeds, BUT only 1 container (no sidecar) — must FAIL
  cat > "$STUB_BIN/kubectl" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"exec ct-mme-nonmesh"*)
    echo "curl_exit=56 http_code=000"
    exit 0
    ;;
  *"exec ct-mme-mesh"*)
    echo "curl_exit=0 http_code=200"
    exit 0
    ;;
  *"pilot-agent request GET stats"*)
    echo "ssl.handshake: 42"
    exit 0
    ;;
  *"get peerauthentication"*)
    echo '{"items":[{"spec":{"mtls":{"mode":"STRICT"}}}]}'
    exit 0
    ;;
  *"get pod ct-mme-mesh-"*"-o jsonpath"*)
    # Only 1 container — no sidecar!
    echo "ct-mme-mesh"
    exit 0
    ;;
  *"get crd"*)
    exit 0
    ;;
  *"get svc test-release"*)
    echo "10.0.0.1"
    exit 0
    ;;
  *"get svc -l"*)
    echo ""
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
SCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/mme-fail-nosidecar.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"no sidecar"* ]] || [[ "$output" == *"FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# Optional negotiation telemetry
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced keeps zero/no-match telemetry unavailable without integer diagnostics" {
  stub_successful_istio_with_telemetry \
    $'ssl.handshake: 0\nother.counter: 9' \
    'listener.address: 0.0.0.0'

  local s="$TEST_TMPDIR/mme-zero-telemetry.yaml"
  make_scenario > "$s"
  run_assert "$s"

  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  [[ "$output" == *"mTLS negotiation telemetry unavailable"* ]]
  [[ "$output" == *'"mtls_evidence":"unavailable"'* ]]
  [[ "$output" != *"integer expected"* ]]
  [[ "$output" != *"negotiation confirmed via"* ]]
}

@test "mesh-mtls-enforced reports only positive handshake counters as negotiation evidence" {
  stub_successful_istio_with_telemetry '' '' 20000

  local s="$TEST_TMPDIR/mme-positive-telemetry.yaml"
  make_scenario > "$s"
  run_assert "$s"

  [ "$status" -eq 0 ]
  [[ "$output" == *"mTLS negotiation confirmed via positive Envoy ssl.handshake counters"* ]]
  [[ "$output" == *'"mtls_evidence":"ssl.handshake_1: 1;ssl.handshake_2: 2;'* ]]
  [[ "$output" != *"ssl.handshake_6: 6"* ]]
  [[ "$output" != *"telemetry unavailable"* ]]
}

@test "mesh-mtls-enforced serializes quoted Linkerd telemetry as valid detail JSON" {
  local metric='tls_connection_open_total{peer="dst",target_addr="10.0.0.1:80"} 3'
  stub_successful_linkerd_with_telemetry "$metric"

  local s="$TEST_TMPDIR/mme-linkerd-positive-telemetry.yaml"
  make_scenario "mme-linkerd-positive-telemetry" 80 linkerd > "$s"
  run_assert "$s"

  [ "$status" -eq 0 ]
  [[ "$output" == *"mTLS negotiation confirmed via positive Linkerd TLS connection counters"* ]]

  local detail
  detail=$(printf '%s\n' "$output" | sed -n 's/^ASSERTION_DETAIL: //p' | tail -1)
  [ -n "$detail" ]
  run jq -e --arg evidence "$metric" \
    '.mesh_type == "linkerd" and .mtls_evidence == $evidence' <<< "$detail"
  [ "$status" -eq 0 ]
}

# ═══════════════════════════════════════════════════════════════════════
# L3 depth header verification
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced.sh carries # DEPTH: L3 header" {
  run grep '^# DEPTH: L3' "$ASSERTS_DIR/mesh-mtls-enforced.sh"
  [ $status -eq 0 ]
}

@test "mesh-mtls-enforced registry entry is L3" {
  local depth
  depth=$(yq '.mesh-mtls-enforced' "$ASSERTS_DIR/registry.yaml")
  [ "$depth" = "L3" ]
}

# ═══════════════════════════════════════════════════════════════════════
# Generalization: no hardcoded consumer names
# ═══════════════════════════════════════════════════════════════════════

@test "mesh-mtls-enforced.sh has no hardcoded 'sample' release name" {
  run grep -n 'sample\.test\.local\|:-sample\b\|RELEASE:-sample' "$ASSERTS_DIR/mesh-mtls-enforced.sh"
  [ $status -ne 0 ]
}

@test "mesh-mtls-enforced.sh uses parameterized RELEASE/NAMESPACE" {
  local count
  count=$(grep -cE '\$\{?RELEASE\}?|\$\{?NS\}?|\$\{?NAMESPACE\}?' "$ASSERTS_DIR/mesh-mtls-enforced.sh" 2>/dev/null)
  [ "${count:-0}" -gt 0 ]
}
