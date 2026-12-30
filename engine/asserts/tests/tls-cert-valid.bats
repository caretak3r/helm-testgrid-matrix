#!/usr/bin/env bats
# tls-cert-valid.bats — Tests for the L3 behavioral assert tls-cert-valid.
# Covers SKIP (no TLS infrastructure), FAIL paths (expired cert, SAN mismatch,
# untrusted CA), and PASS path (valid cert with matching SAN).
#
# Non-live tests use stubbed kubectl and openssl to control cert verification.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"
PROJECT_DIR="$REPO_ROOT/examples/sample-product-chart"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/tcv-bats-XXXXXX)"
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
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/tcv-dummy}" 2>/dev/null || true
}

run_assert() {
  PROJECT_DIR="$PROJECT_DIR" run "$ASSERTS_DIR/tls-cert-valid.sh" "$1" "${2:-0}"
}

# ── Basic scenario fixture ───────────────────────────────────────────────
make_scenario() {
  local id="${1:-tls-test}"
  local port="${2:-443}"
  local tls_secret="${3:-test-release-tls}"
  local tls_host="${4:-test-release.test-ns.svc}"
  cat <<EOF
id: ${id}
name: TLS cert valid test
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: tls-cert-valid
    namespace: test-ns
    port: ${port}
    tls_secret: "${tls_secret}"
    tls_host: "${tls_host}"
EOF
}

# ── Fake cert data (short base64 strings — not real certs, test stubs only)
FAKE_CERT_B64="ZmFrZS1jZXJ0LWRhdGEtZm9yLXRlc3RpbmcK"
FAKE_KEY_B64="ZmFrZS1rZXktZGF0YS1mb3ItdGVzdGluZwo="
FAKE_CA_B64="ZmFrZS1jYS1kYXRhLWZvci10ZXN0aW5nCg=="

# ═══════════════════════════════════════════════════════════════════════
# TLS Secret absent: SKIP object_absent when defaulted, FAIL when explicit
# ═══════════════════════════════════════════════════════════════════════

@test "tls-cert-valid SKIPs object_absent when the defaulted TLS Secret does not exist" {
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"get secret test-release-tls"*"jsonpath"*)
    echo '{"no-keys":"none"}'
    ;;
  *"get secret test-release-tls"*)
    echo 'Error from server (NotFound): secrets "test-release-tls" not found' >&2; exit 1
    ;;
  *"get secret"*)
    echo 'Error from server (NotFound): secrets "test-release-tls" not found' >&2; exit 1
    ;;
  *"get svc"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/tcv-skip-nosecret.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].tls_secret)' "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: SKIP"* ]]
  [[ "$output" == *'ASSERTION_DETAIL: {"reason":"object_absent"'* ]]
}

@test "tls-cert-valid SKIPs non-failing (exit 0)" {
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"get secret test-release-tls"*)
    echo 'Error from server (NotFound): secrets "test-release-tls" not found' >&2; exit 1
    ;;
  *"get secret"*)
    echo 'Error from server (NotFound): secrets "test-release-tls" not found' >&2; exit 1
    ;;
  *"get svc"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/tcv-skip-exit.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].tls_secret)' "$s"
  run_assert "$s"
  [ $status -eq 0 ]
}

@test "tls-cert-valid FAILs when an explicit tls_secret does not exist" {
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"get secret"*) exit 1 ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"

  local s="$TEST_TMPDIR/tcv-explicit-nosecret.yaml"
  make_scenario "tcv-explicit" 443 "typo-tls" > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"typo-tls"* ]]
}

# Secret exists but carries neither tls.crt nor tls.key.
stub_secret_without_keys() {
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"get secret"*"jsonpath"*) echo '{"other":"eA=="}' ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"
}

@test "tls-cert-valid FAILs when an explicit tls_secret lacks tls.crt/tls.key" {
  stub_secret_without_keys
  local s="$TEST_TMPDIR/tcv-explicit-nokeys.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"missing tls.crt or tls.key"* ]]
}

@test "tls-cert-valid SKIPs object_absent when a defaulted tls_secret lacks tls.crt/tls.key" {
  stub_secret_without_keys
  local s="$TEST_TMPDIR/tcv-default-nokeys.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].tls_secret)' "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: SKIP"* ]]
  [[ "$output" == *'ASSERTION_DETAIL: {"reason":"object_absent"'* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: expired cert — checkend returns non-zero
# ═══════════════════════════════════════════════════════════════════════

@test "tls-cert-valid FAILs when cert is expired" {
  cat > "$STUB_BIN/kubectl" <<STUB
#!/usr/bin/env bash
FAKE_CERT="${FAKE_CERT_B64}"
FAKE_KEY="${FAKE_KEY_B64}"
case "\$*" in
  *"get secret test-release-tls"*"tls.crt"*)
    echo "\$FAKE_CERT"
    ;;
  *"get secret test-release-tls"*"tls.key"*)
    echo "\$FAKE_KEY"
    ;;
  *"get secret test-release-tls"*"ca.crt"*)
    echo "\$FAKE_CERT"
    ;;
  *"get secret test-release-tls"*"jsonpath='{.data}'"*)
    echo '{"tls.crt":"dummy","tls.key":"dummy"}'
    ;;
  *"get secret test-release-tls"*"-o jsonpath"*)
    echo '{"tls.crt":"dummy","tls.key":"dummy"}'
    ;;
  *"get secret test-release-tls"*)
    echo "TLS Secret exists"
    exit 0
    ;;
  *"run"*)
    echo "200"
    ;;
  *"get svc"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"

  # openssl: checkend fails (expired)
  cat > "$STUB_BIN/openssl" <<'STUB2'
#!/usr/bin/env bash
case "$*" in
  *"x509"*"-checkend"*)
    echo "Certificate will expire" >&2
    exit 1
    ;;
  *"x509"*"subjectAltName"*)
    echo "X509v3 Subject Alternative Name: DNS:test-release.test-ns.svc"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
STUB2
  chmod +x "$STUB_BIN/openssl"

  local s="$TEST_TMPDIR/tcv-fail-expired.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: SAN mismatch — SAN does not contain the configured host
# ═══════════════════════════════════════════════════════════════════════

@test "tls-cert-valid FAILs when SAN does not match host" {
  cat > "$STUB_BIN/kubectl" <<STUB
#!/usr/bin/env bash
FAKE_CERT="${FAKE_CERT_B64}"
FAKE_KEY="${FAKE_KEY_B64}"
case "\$*" in
  *"get secret test-release-tls"*"tls.crt"*)
    echo "\$FAKE_CERT"
    ;;
  *"get secret test-release-tls"*"tls.key"*)
    echo "\$FAKE_KEY"
    ;;
  *"get secret test-release-tls"*"ca.crt"*)
    echo "\$FAKE_CERT"
    ;;
  *"get secret test-release-tls"*"jsonpath='{.data}'"*)
    echo '{"tls.crt":"dummy","tls.key":"dummy"}'
    ;;
  *"get secret test-release-tls"*"-o jsonpath"*)
    echo '{"tls.crt":"dummy","tls.key":"dummy"}'
    ;;
  *"get secret test-release-tls"*)
    echo "TLS Secret exists"
    exit 0
    ;;
  *"run"*)
    echo "200"
    ;;
  *"get svc"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"

  # openssl: checkend passes, but SAN is wrong
  cat > "$STUB_BIN/openssl" <<'STUB2'
#!/usr/bin/env bash
case "$*" in
  *"x509"*"-checkend"*)
    echo "Certificate will not expire"
    exit 0
    ;;
  *"x509"*"subjectAltName"*)
    echo "X509v3 Subject Alternative Name: DNS:wrong.example.com"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
STUB2
  chmod +x "$STUB_BIN/openssl"

  local s="$TEST_TMPDIR/tcv-fail-san.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"SAN"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# FAIL: untrusted CA — curl returns TLS error
# ═══════════════════════════════════════════════════════════════════════

@test "tls-cert-valid FAILs when CA is untrusted (curl verify fails)" {
  cat > "$STUB_BIN/kubectl" <<STUB
#!/usr/bin/env bash
FAKE_CERT="${FAKE_CERT_B64}"
FAKE_KEY="${FAKE_KEY_B64}"
case "\$*" in
  *"get secret test-release-tls"*"tls.crt"*)
    echo "\$FAKE_CERT"
    ;;
  *"get secret test-release-tls"*"tls.key"*)
    echo "\$FAKE_KEY"
    ;;
  *"get secret test-release-tls"*"ca.crt"*)
    echo ""
    ;;
  *"get secret test-release-tls"*"jsonpath='{.data}'"*)
    echo '{"tls.crt":"dummy","tls.key":"dummy"}'
    ;;
  *"get secret test-release-tls"*"-o jsonpath"*)
    echo '{"tls.crt":"dummy","tls.key":"dummy"}'
    ;;
  *"get secret test-release-tls"*)
    echo "TLS Secret exists"
    exit 0
    ;;
  *"delete pod"*)
    exit 0
    ;;
  *"run"*)
    exit 0
    ;;
  *"get pod"*"jsonpath"*)
    echo "Succeeded"
    ;;
  *"logs"*)
    echo "000"
    ;;
  *"get svc"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"

  # openssl: checkend passes (cert itself is not expired)
  cat > "$STUB_BIN/openssl" <<'STUB2'
#!/usr/bin/env bash
case "$*" in
  *"x509"*"-checkend"*)
    echo "Certificate will not expire"
    exit 0
    ;;
  *"x509"*"subjectAltName"*)
    echo "X509v3 Subject Alternative Name: DNS:test-release.test-ns.svc"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
STUB2
  chmod +x "$STUB_BIN/openssl"

  local s="$TEST_TMPDIR/tcv-fail-untrusted.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# PASS: valid cert, SAN matches, CA trusted
# ═══════════════════════════════════════════════════════════════════════

@test "tls-cert-valid PASSes when valid cert served with matching SAN" {
  cat > "$STUB_BIN/kubectl" <<STUB
#!/usr/bin/env bash
FAKE_CERT="${FAKE_CERT_B64}"
FAKE_KEY="${FAKE_KEY_B64}"
case "\$*" in
  *"get secret test-release-tls"*"tls.crt"*)
    echo "\$FAKE_CERT"
    ;;
  *"get secret test-release-tls"*"tls.key"*)
    echo "\$FAKE_KEY"
    ;;
  *"get secret test-release-tls"*"ca.crt"*)
    echo "\$FAKE_CERT"
    ;;
  *"get secret test-release-tls"*"jsonpath='{.data}'"*)
    echo '{"tls.crt":"dummy","tls.key":"dummy","ca.crt":"dummy"}'
    ;;
  *"get secret test-release-tls"*"-o jsonpath"*)
    echo '{"tls.crt":"dummy","tls.key":"dummy","ca.crt":"dummy"}'
    ;;
  *"get secret test-release-tls"*)
    echo "TLS Secret exists"
    exit 0
    ;;
  *"delete pod"*)
    exit 0
    ;;
  *"run"*)
    exit 0
    ;;
  *"get pod"*"jsonpath"*)
    echo "Succeeded"
    ;;
  *"logs"*)
    echo "200"
    ;;
  *"get svc"*)
    echo "10.0.0.1"
    ;;
  *)
    exit 0
    ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"

  # openssl: checkend passes, SAN matches
  cat > "$STUB_BIN/openssl" <<'STUB2'
#!/usr/bin/env bash
case "$*" in
  *"x509"*"-checkend"*)
    echo "Certificate will not expire"
    exit 0
    ;;
  *"x509"*"subjectAltName"*)
    echo "X509v3 Subject Alternative Name: DNS:test-release.test-ns.svc"
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
STUB2
  chmod +x "$STUB_BIN/openssl"

  local s="$TEST_TMPDIR/tcv-pass.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

# A healthy endpoint whose certificate names $1 in its SAN and answers 200.
stub_valid_tls_for() {
  cat > "$STUB_BIN/kubectl" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *"get secret test-release-tls"*"tls.crt"*|*"get secret test-release-tls"*"ca.crt"*) echo "${FAKE_CERT_B64}" ;;
  *"get secret test-release-tls"*"tls.key"*) echo "${FAKE_KEY_B64}" ;;
  *"get secret test-release-tls"*"jsonpath"*) echo '{"tls.crt":"d","tls.key":"d","ca.crt":"d"}' ;;
  *"get pod"*"jsonpath"*) echo "Succeeded" ;;
  *"logs"*) echo "200" ;;
  *"get svc"*) echo "10.0.0.1" ;;
  *) exit 0 ;;
esac
STUB
  cat > "$STUB_BIN/openssl" <<STUB2
#!/usr/bin/env bash
case "\$*" in
  *"subjectAltName"*) echo "X509v3 Subject Alternative Name: DNS:$1" ;;
esac
exit 0
STUB2
  chmod +x "$STUB_BIN/kubectl" "$STUB_BIN/openssl"
}

@test "tls-cert-valid FAILs when tls_host names a namespace other than the probed one, even if SAN and HTTPS match" {
  stub_valid_tls_for test-release.stale-ns.svc
  local s="$TEST_TMPDIR/tcv-stale-ns.yaml"
  make_scenario tls-stale 443 test-release-tls test-release.stale-ns.svc > "$s"
  run_assert "$s"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"host_namespace_mismatch"* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
}

@test "tls-cert-valid FAILs a .svc.cluster.local tls_host that names another namespace" {
  stub_valid_tls_for test-release.stale-ns.svc.cluster.local
  local s="$TEST_TMPDIR/tcv-stale-fqdn.yaml"
  make_scenario tls-stale-fqdn 443 test-release-tls test-release.stale-ns.svc.cluster.local > "$s"
  run_assert "$s"
  [ "$status" -eq 1 ]
  [[ "$output" == *"host_namespace_mismatch"* ]]
}

@test "tls-cert-valid still PASSes a .svc.cluster.local tls_host in the probed namespace and a custom hostname" {
  local host s
  for host in test-release.test-ns.svc.cluster.local app.example.com; do
    stub_valid_tls_for "$host"
    s="$TEST_TMPDIR/tcv-ok-$host.yaml"
    make_scenario tls-ok 443 test-release-tls "$host" > "$s"
    run_assert "$s"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  done
}

@test "tls-cert-valid passes a quote-bearing tls_host as one --resolve argv element" {
  local rec="$TEST_TMPDIR/kubectl-args.txt" sentinel="$TEST_TMPDIR/pwned"
  local host="h';touch $sentinel;'"
  cat > "$STUB_BIN/kubectl" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do printf 'ARG<%s>\n' "\$a" >> "$rec"; done
case "\$*" in
  *"get secret test-release-tls"*"tls.crt"*|*"get secret test-release-tls"*"ca.crt"*) echo "${FAKE_CERT_B64}" ;;
  *"get secret test-release-tls"*"tls.key"*) echo "${FAKE_KEY_B64}" ;;
  *"get secret test-release-tls"*"jsonpath"*) echo '{"tls.crt":"d","tls.key":"d","ca.crt":"d"}' ;;
  *"get pod"*"jsonpath"*) echo "Succeeded" ;;
  *"logs"*) echo "200" ;;
  *"get svc"*) echo "10.0.0.1" ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"

  cat > "$STUB_BIN/openssl" <<STUB2
#!/usr/bin/env bash
case "\$*" in
  *"subjectAltName"*) echo "DNS:$host" ;;
esac
exit 0
STUB2
  chmod +x "$STUB_BIN/openssl"

  local s="$TEST_TMPDIR/tcv-poison.yaml"
  make_scenario tls-poison 443 test-release-tls "$host" > "$s"
  run_assert "$s"
  [ "$(grep -cFx "ARG<$host:443:10.0.0.1>" "$rec")" -eq 1 ]
  [ "$(grep -cFx "ARG<$host:443>" "$rec")" -eq 1 ]
  # the payload appears only in the two data arguments, never in the sh -c script
  [ "$(grep -cF touch "$rec")" -eq 2 ]
  [ ! -e "$sentinel" ]
}

@test "tls-cert-valid FAILs, not SKIPs, when the TLS Secret lookup is forbidden" {
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"get secret"*) echo 'Error from server (Forbidden): secrets "test-release-tls" is forbidden' >&2; exit 1 ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"
  local s="$TEST_TMPDIR/tcv-forbidden.yaml"
  make_scenario > "$s"
  yq -i 'del(.asserts[0].tls_secret)' "$s"
  run_assert "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"cannot read TLS Secret"* ]]
  [[ "$output" != *"ASSERTION_RESULT: SKIP"* ]]
}

# ── retries / timeout ────────────────────────────────────────────────────
# Stubs: logs returns each code in $1.. per probe (last one repeats), pod phase
# comes from $PHASE. Every kubectl `run` and `get pod` call is logged to $rec.
stub_probe_env() {
  local phase="$1"; shift
  local codes="$*"
  RUN_LOG="$TEST_TMPDIR/runs.log"; POLL_LOG="$TEST_TMPDIR/polls.log"
  : > "$RUN_LOG"; : > "$POLL_LOG"
  printf '%s\n' $codes > "$TEST_TMPDIR/codes"
  cat > "$STUB_BIN/kubectl" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *"get secret test-release-tls"*"tls.crt"*|*"get secret test-release-tls"*"ca.crt"*) echo "${FAKE_CERT_B64}" ;;
  *"get secret test-release-tls"*"tls.key"*) echo "${FAKE_KEY_B64}" ;;
  *"get secret test-release-tls"*"jsonpath"*) echo '{"tls.crt":"d","tls.key":"d","ca.crt":"d"}' ;;
  *" run "*) echo run >> "$RUN_LOG" ;;
  *"get pod"*"jsonpath"*) echo poll >> "$POLL_LOG"; echo "$phase" ;;
  *"logs"*)
    n=\$(wc -l < "$RUN_LOG" | tr -d ' ')
    sed -n "\${n}p" "$TEST_TMPDIR/codes" | grep . || tail -1 "$TEST_TMPDIR/codes"
    ;;
  *"get svc"*) echo "10.0.0.1" ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"
  cat > "$STUB_BIN/openssl" <<'STUB2'
#!/usr/bin/env bash
case "$*" in
  *"subjectAltName"*) echo "DNS:test-release.test-ns.svc" ;;
esac
exit 0
STUB2
  chmod +x "$STUB_BIN/openssl"
  # no real sleeping: record the poll-loop sleeps instead
  printf '#!/usr/bin/env bash\necho "$1" >> "%s/sleeps.log"\n' "$TEST_TMPDIR" > "$STUB_BIN/sleep"
  chmod +x "$STUB_BIN/sleep"
  export WAIT_BACKOFF_SLEEP_CMD=true
}

@test "tls-cert-valid retries a 503 probe and PASSes once the endpoint serves 200" {
  stub_probe_env Succeeded 503 200
  local s="$TEST_TMPDIR/tcv-retry.yaml"
  make_scenario > "$s"
  printf '    retries: 2\n' >> "$s"
  run_assert "$s"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  [ "$(wc -l < "$RUN_LOG" | tr -d ' ')" -ge 2 ]
}

@test "tls-cert-valid with retries: 0 probes once and FAILs on 503" {
  stub_probe_env Succeeded 503 200
  local s="$TEST_TMPDIR/tcv-noretry.yaml"
  make_scenario > "$s"
  printf '    retries: 0\n' >> "$s"
  run_assert "$s"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"http_status_mismatch"* ]]
  [ "$(wc -l < "$RUN_LOG" | tr -d ' ')" -eq 1 ]
}

@test "tls-cert-valid bounds the pod poll loop by the scenario timeout, not 90s" {
  stub_probe_env Pending
  local s="$TEST_TMPDIR/tcv-timeout.yaml"
  make_scenario > "$s"
  printf '    timeout: 4s\n' >> "$s"
  run_assert "$s"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  # 4s budget / 2s sleep = 2 polls (the old hardcoded 90s loop polls 45 times)
  [ "$(wc -l < "$POLL_LOG" | tr -d ' ')" -eq 2 ]
}

# The Service has no app.kubernetes.io/instance label and a name other than the
# release: only the release manifest names it. The stub answers `get -f -` with
# the manifest documents; every selector query and the by-name lookup find nothing.
stub_manifest_only_svc() {
  stub_probe_env Succeeded 200
  mv "$STUB_BIN/kubectl" "$STUB_BIN/kubectl-base"
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"get -f"*) jq -sc '{apiVersion: "v1", kind: "List", items: .}' ;;
  *"get svc"*"-o json") echo '{"apiVersion":"v1","kind":"List","items":[]}' ;;
  *"get svc web "*) echo "10.0.0.7" ;;
  *"get svc"*) exit 1 ;;
  *) exec "$(dirname "$0")/kubectl-base" "$@" ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl"
  cat > "$MANIFEST" <<'EOF'
---
apiVersion: v1
kind: Service
metadata:
  name: web
spec: {}
EOF
}

@test "tls-cert-valid finds a Service that only the release manifest names" {
  stub_manifest_only_svc
  local s="$TEST_TMPDIR/tcv-manifest-only.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Product Service: web.test-ns.svc.cluster.local (ClusterIP: 10.0.0.7)"* ]]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

@test "tls-cert-valid FAILs with the cause when helm cannot read the release manifest" {
  stub_manifest_only_svc
  export HELM_FAIL=1
  local s="$TEST_TMPDIR/tcv-helm-fail.yaml"
  make_scenario > "$s"
  run_assert "$s"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" == *"helm get manifest test-release -n test-ns failed"* ]]
  [[ "$output" == *"live query failed: release_objects service -n test-ns"* ]]
}
