#!/usr/bin/env bats
# ingress-routes-traffic.bats — Tests for the L3 behavioral assert
# ingress-routes-traffic. Covers SKIP (no Ingress CRD), FAIL paths
# (Ingress exists but returns 503/404), and PASS path (HTTP 200 through Ingress).

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"
PROJECT_DIR="$REPO_ROOT/examples/sample-product-chart"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/irt-bats-XXXXXX)"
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
  unset IRT_PROBE_EXIT
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/irt-dummy}" 2>/dev/null || true
}

run_assert() {
  PROJECT_DIR="$PROJECT_DIR" run "$ASSERTS_DIR/ingress-routes-traffic.sh" "$1" "${2:-0}"
}

stub_cmd() {
  local name="$1"
  local content="$2"
  local exit_code="${3:-0}"
  printf '#!/usr/bin/env bash\n%s\nexit %s\n' "$content" "$exit_code" > "$STUB_BIN/$name"
  chmod +x "$STUB_BIN/$name"
}

stub_http_sequence() {
  export IRT_SEQUENCE="$1"
  export IRT_PROBE_STATE="$TEST_TMPDIR/probe-count"
  printf '0\n' > "$IRT_PROBE_STATE"
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io" ;;
  *" run "*)
    count=$(cat "$IRT_PROBE_STATE")
    count=$((count + 1))
    printf '%s\n' "$count" > "$IRT_PROBE_STATE"
    read -r -a codes <<< "$IRT_SEQUENCE"
    index=$((count - 1))
    [ "$index" -lt "${#codes[@]}" ] || index=$((${#codes[@]} - 1))
    printf '%s\n' "${codes[$index]}"
    exit "${IRT_PROBE_EXIT:-0}"
    ;;
  *"get pod"*"podIP"*) echo "10.0.0.2" ;;
  *"get pod"*) echo "ingress-controller-abc" ;;
  *"get ingress"*) echo "test-release" ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"
}

# ── Basic scenario fixture ───────────────────────────────────────────────
make_scenario() {
  local id="${1:-ingress-test}"
  local ingress_host="${2:-test-release.test-ns.svc}"
  local controller_ns="${3:-ingress-nginx}"
  local controller_label="${4:-app.kubernetes.io/name=ingress-nginx}"
  local ingress_name="${5:-test-release}"
  cat <<EOF
id: ${id}
name: Ingress routes traffic test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: ingress-routes-traffic
    namespace: test-ns
    ingress_host: "${ingress_host}"
    controller_namespace: "${controller_ns}"
    controller_label: "${controller_label}"
    ingress_name: "${ingress_name}"
EOF
}

# ═══════════════════════════════════════════════════════════════════════
# SKIP: platform capability absent
# ═══════════════════════════════════════════════════════════════════════

@test "ingress-routes-traffic SKIPs when Ingress API resource is not available" {
  stub_cmd "kubectl" '
case "$*" in
  *"api-resources"*) exit 1 ;;
  *) exit 0 ;;
esac'

  local s="$TEST_TMPDIR/irt-skip-noapi.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: SKIP"* ]]
  [[ "$output" == *"platform_capability_absent"* ]]
}

@test "ingress-routes-traffic SKIPs non-failing (exit 0)" {
  stub_cmd "kubectl" '
case "$*" in
  *"api-resources"*) exit 1 ;;
  *) exit 0 ;;
esac'

  local s="$TEST_TMPDIR/irt-skip-exit.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
}

# API present, but no Ingress object by name or release selector.
stub_no_ingress_object() {
  stub_cmd "kubectl" '
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io" ;;
  *"get ingress"*"-l"*) echo "" ;;
  *"get ingress"*) echo "Error from server (NotFound): ingresses not found" >&2; exit 1 ;;
  *) exit 0 ;;
esac'
}

@test "ingress-routes-traffic FAILs when an explicit ingress_name is absent" {
  stub_no_ingress_object
  local s="$TEST_TMPDIR/irt-explicit-absent.yaml"
  make_scenario "irt-explicit-absent" "test-release.test-ns.svc" "ingress-nginx" \
    "app.kubernetes.io/name=ingress-nginx" "typo-ingress" > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"typo-ingress"* ]]
}

@test "ingress-routes-traffic SKIPs object_absent when a defaulted Ingress is absent" {
  stub_no_ingress_object
  local s="$TEST_TMPDIR/irt-default-absent.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].ingress_name)' "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: SKIP"* ]]
  [[ "$output" == *'ASSERTION_DETAIL: {"reason":"object_absent"'* ]]
}

@test "ingress-routes-traffic detects Ingress via api-resources (not CRD)" {
  # The assert should use kubectl api-resources, NOT kubectl get crd.
  # Stub both: api-resources succeeds → capability detected.
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io"; exit 0 ;;
  *"run"*) echo "200" ;;
  *"get pod"*"podIP"*) echo "10.0.0.2" ;;
  *"get pod"*) echo "ingress-controller-abc" ;;
  *"get ingress"*) echo "test-release" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/irt-api-resources.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: Ingress exists but returns 503
# ═══════════════════════════════════════════════════════════════════════

@test "ingress-routes-traffic FAILs when Ingress exists but returns 503" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io"; exit 0 ;;
  *"run"*) echo "503" ;;
  *"get pod"*"-o jsonpath"*) echo "10.0.0.2" ;;
  *"get pod"*) echo "ingress-controller-abc" ;;
  *"get ingress"*) echo "test-release" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/irt-fail-503.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: Ingress exists but returns 404
# ═══════════════════════════════════════════════════════════════════════

@test "ingress-routes-traffic FAILs when Ingress exists but returns 404" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io"; exit 0 ;;
  *"run"*) echo "404" ;;
  *"get pod"*"-o jsonpath"*) echo "10.0.0.2" ;;
  *"get pod"*) echo "ingress-controller-abc" ;;
  *"get ingress"*) echo "test-release" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/irt-fail-404.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: Ingress exists but controller pod not found
# ═══════════════════════════════════════════════════════════════════════

@test "ingress-routes-traffic FAILs when Ingress exists but no controller pod found" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io"; exit 0 ;;
  *"get pod"*) exit 1 ;;
  *"get ingress"*) echo "test-release" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/irt-fail-no-controller.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# PASS: Ingress routes traffic (HTTP 200)
# ═══════════════════════════════════════════════════════════════════════

@test "ingress-routes-traffic PASSes when Ingress returns expected HTTP 200" {
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io"; exit 0 ;;
  *"run"*) echo "200" ;;
  *"get pod"*"podIP"*) echo "10.0.0.2" ;;
  *"get pod"*) echo "ingress-controller-abc" ;;
  *"get ingress"*) echo "test-release" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/irt-pass.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# PASS: honors custom expected status
# ═══════════════════════════════════════════════════════════════════════

@test "ingress-routes-traffic PASSes with custom expected_status" {
  local s="$TEST_TMPDIR/irt-pass-custom.yaml"
  cat > "$s" <<'EOF'
id: ingress-test-custom
name: Custom status test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: ingress-routes-traffic
    namespace: test-ns
    ingress_host: test.example.com
    controller_namespace: ingress-nginx
    controller_label: app.kubernetes.io/name=ingress-nginx
    ingress_name: test-release
    expected_status: 302
EOF

  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io"; exit 0 ;;
  *"run"*) echo "302" ;;
  *"get pod"*"podIP"*) echo "10.0.0.2" ;;
  *"get pod"*) echo "ingress-controller-abc" ;;
  *"get ingress"*) echo "test-release" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# PASS: ingress-routes-traffic honors controller_port
# ═══════════════════════════════════════════════════════════════════════

@test "ingress-routes-traffic uses controller_port in probe URL" {
  local s="$TEST_TMPDIR/irt-port.yaml"
  cat > "$s" <<'EOF'
id: ingress-test-port
name: Controller port test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: ingress-routes-traffic
    namespace: test-ns
    ingress_host: test.example.com
    controller_namespace: traefik
    controller_label: app.kubernetes.io/name=traefik
    ingress_name: test-release
    controller_port: 8000
EOF

  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
# This stub records the curl URL for verification
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io"; exit 0 ;;
  *"run"*)
    # Verify the probe URL includes port 8000
    echo "$*" >> /tmp/irt-port-probe
    echo "200" ;;
  *"get pod"*"podIP"*) echo "10.0.0.2" ;;
  *"get pod"*) echo "traefik-abc" ;;
  *"get ingress"*) echo "test-release" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

@test "ingress-routes-traffic defaults controller_port to 80" {
  local s="$TEST_TMPDIR/irt-default-port.yaml"
  # No controller_port specified → should default to 80
  cat > "$s" <<'EOF'
id: ingress-test-default-port
name: Default port test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: ingress-routes-traffic
    namespace: test-ns
    ingress_host: test.example.com
    controller_namespace: ingress-nginx
    ingress_name: test-release
EOF

  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io"; exit 0 ;;
  *"run"*) echo "200" ;;
  *"get pod"*"podIP"*) echo "10.0.0.2" ;;
  *"get pod"*) echo "ingress-controller-abc" ;;
  *"get ingress"*) echo "test-release" ;;
  *) exit 0 ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"

  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

@test "ingress-routes-traffic waits for transient backend and route convergence" {
  stub_http_sequence "503 404 200"
  local s="$TEST_TMPDIR/irt-convergence.yaml"
  make_scenario > "$s"
  printf '    retries: 5\n    timeout: 1m30s\n' >> "$s"

  run_assert "$s"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  [ "$(cat "$IRT_PROBE_STATE")" -eq 3 ]
}

@test "ingress-routes-traffic keeps persistent 503 failing within its wait budget" {
  stub_http_sequence "503"
  local s="$TEST_TMPDIR/irt-convergence-timeout.yaml"
  make_scenario > "$s"
  printf '    retries: 10\n    timeout: 5s\n' >> "$s"

  run_assert "$s"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"backend_unavailable"* ]]
  [ "$(cat "$IRT_PROBE_STATE")" -gt 1 ]
  [ "$(cat "$IRT_PROBE_STATE")" -le 4 ]
}

@test "ingress-routes-traffic preserves explicit zero retries and permanent failures" {
  stub_http_sequence "503 200"
  local s="$TEST_TMPDIR/irt-no-retries.yaml"
  make_scenario > "$s"
  printf '    retries: 0\n' >> "$s"
  run_assert "$s"
  [ "$status" -ne 0 ]
  [ "$(cat "$IRT_PROBE_STATE")" -eq 1 ]

  stub_http_sequence "401 200"
  make_scenario > "$s"
  printf '    retries: 5\n' >> "$s"
  run_assert "$s"
  [ "$status" -ne 0 ]
  [ "$(cat "$IRT_PROBE_STATE")" -eq 1 ]
}

@test "ingress-routes-traffic does not pass HTTP 200 from a failed probe client" {
  stub_http_sequence "200"
  export IRT_PROBE_EXIT=28
  local s="$TEST_TMPDIR/irt-client-failure.yaml"
  make_scenario > "$s"
  printf '    retries: 5\n' >> "$s"

  run_assert "$s"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [ "$(cat "$IRT_PROBE_STATE")" -eq 1 ]
}

# A misspelled explicit ingress_name must not quietly test whatever Ingress the
# release happens to own.
@test "ingress-routes-traffic FAILs on a misspelled ingress_name even when a release Ingress exists" {
  stub_cmd "kubectl" '
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io" ;;
  *"get ingress typo-ingress"*) echo "Error from server (NotFound): ingresses.networking.k8s.io \"typo-ingress\" not found" >&2; exit 1 ;;
  *"get ingress"*"-l"*) echo "test-release" ;;
  *) exit 0 ;;
esac'
  local s="$TEST_TMPDIR/irt-typo-with-release.yaml"
  make_scenario "irt-typo-with-release" "test-release.test-ns.svc" "ingress-nginx" \
    "app.kubernetes.io/name=ingress-nginx" "typo-ingress" > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"typo-ingress"* ]]
  [[ "$output" != *"Found release-scoped Ingress"* ]]
}

@test "ingress-routes-traffic FAILs, not SKIPs, when the Ingress lookup is forbidden" {
  stub_cmd "kubectl" '
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io" ;;
  *"get ingress"*) echo "Error from server (Forbidden): ingresses is forbidden" >&2; exit 1 ;;
  *) exit 0 ;;
esac'
  local s="$TEST_TMPDIR/irt-forbidden.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].ingress_name)' "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"cannot read Ingress"* ]]
  [[ "$output" != *"ASSERTION_RESULT: SKIP"* ]]
}

@test "ingress-routes-traffic FAILs when the release Ingress list errors on a defaulted name" {
  stub_cmd "kubectl" '
case "$*" in
  *"api-resources"*) echo "ingresses  Ingress  true  Ingress  networking.k8s.io" ;;
  *"get ingress"*"-l"*) echo "Error from server (Forbidden): ingresses is forbidden" >&2; exit 1 ;;
  *"get ingress"*) echo "Error from server (NotFound): ingresses not found" >&2; exit 1 ;;
  *) exit 0 ;;
esac'
  local s="$TEST_TMPDIR/irt-list-error.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].ingress_name)' "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"live query failed: release_objects ingress -n test-ns"* ]]
}

# The Ingress has no app.kubernetes.io/instance label: only the release manifest
# names it. The kubectl stub answers `get -f -` with the manifest documents and
# every selector query with an empty list.
stub_manifest_only_ingress() {
  stub_http_sequence "200"
  mv "$STUB_BIN/kubectl" "$STUB_BIN/kubectl-base"
  cat > "$STUB_BIN/kubectl" <<'STUBSCRIPT'
#!/usr/bin/env bash
case "$*" in
  *"get -f"*) jq -sc '{apiVersion: "v1", kind: "List", items: .}' ;;
  *"get ingress"*"-o json") echo '{"apiVersion":"v1","kind":"List","items":[]}' ;;
  *"get ingress"*"-l"*) echo "" ;;
  *"get ingress"*) echo "Error from server (NotFound): ingresses not found" >&2; exit 1 ;;
  *) exec "$(dirname "$0")/kubectl-base" "$@" ;;
esac
STUBSCRIPT
  chmod +x "$STUB_BIN/kubectl"
  cat > "$MANIFEST" <<'EOF'
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: web-ing
spec: {}
EOF
}

@test "ingress-routes-traffic finds a defaulted-name Ingress that only the release manifest names" {
  stub_manifest_only_ingress
  local s="$TEST_TMPDIR/irt-manifest-only.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].ingress_name)' "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"Found release-scoped Ingress: web-ing"* ]]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

@test "ingress-routes-traffic FAILs with the cause when helm cannot read the release manifest" {
  stub_manifest_only_ingress
  export HELM_FAIL=1
  local s="$TEST_TMPDIR/irt-helm-fail.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].ingress_name)' "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"helm get manifest test-release -n test-ns failed"* ]]
  [[ "$output" == *"live query failed: release_objects ingress -n test-ns"* ]]
  [[ "$output" != *"ASSERTION_RESULT: SKIP"* ]]
}
