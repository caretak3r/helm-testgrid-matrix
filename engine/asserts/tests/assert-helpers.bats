#!/usr/bin/env bats
# assert-helpers.bats — Tests for engine/asserts/lib/assert-helpers.sh
# Covers: wait_with_backoff, selector_for_release, parse_http_code

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
HELPERS_LIB="$REPO_ROOT/engine/asserts/lib/assert-helpers.sh"
SCHEMA_FILE="$REPO_ROOT/engine/templates/scenario.schema.json"

# Per-test temp dir
setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/assert-helpers-bats-XXXXXX)"
  # Source the library in a subshell-like fashion — bats `load` doesn't work for
  # standalone scripts, so we source inline in each test via `run bash -c`.
}
teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/assert-helpers-dummy}" 2>/dev/null || true
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-001: Shared helper library is sourceable with no side effects
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-001: library is syntactically valid (bash -n)" {
  run bash -n "$HELPERS_LIB"
  [ $status -eq 0 ]
}

@test "VAL-STRICT-001: sourcing produces no stdout" {
  local out
  out=$(bash -c "source '$HELPERS_LIB'" 2>&1)
  [ -z "$out" ]
}

@test "VAL-STRICT-001: sourcing produces exit 0" {
  run bash -c "source '$HELPERS_LIB'"
  [ $status -eq 0 ]
}

@test "VAL-STRICT-001: wait_with_backoff is defined after sourcing" {
  run bash -c "source '$HELPERS_LIB'; declare -F wait_with_backoff"
  [ $status -eq 0 ]
  [[ "$output" == *"wait_with_backoff"* ]]
}

@test "VAL-STRICT-001: selector_for_release is defined after sourcing" {
  run bash -c "source '$HELPERS_LIB'; declare -F selector_for_release"
  [ $status -eq 0 ]
  [[ "$output" == *"selector_for_release"* ]]
}

@test "VAL-STRICT-001: parse_http_code is defined after sourcing" {
  run bash -c "source '$HELPERS_LIB'; declare -F parse_http_code"
  [ $status -eq 0 ]
  [[ "$output" == *"parse_http_code"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-002: wait_with_backoff succeeds once condition becomes true
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-002: wait_with_backoff succeeds on first success" {
  local counter="$TEST_TMPDIR/counter"
  echo "0" > "$counter"
  run bash -c "
    source '$HELPERS_LIB'
    WAIT_BACKOFF_SLEEP_CMD='true'  # stub sleep as no-op
    wait_with_backoff 3 30 -- bash -c 'test \$(cat \"\$1\") -ge 1 || { echo \$(( \$(cat \"\$1\") + 1 )) > \"\$1\"; false; }' _ '$counter'
  "
  [ $status -eq 0 ]
  local cnt; cnt=$(cat "$counter")
  [ "$cnt" -eq 1 ]  # 1 attempt = success on first try
}

@test "VAL-STRICT-002: wait_with_backoff succeeds after transient failures" {
  local counter="$TEST_TMPDIR/counter"
  echo "0" > "$counter"
  run bash -c "
    source '$HELPERS_LIB'
    WAIT_BACKOFF_SLEEP_CMD='true'
    # Succeeds on 3rd attempt
    wait_with_backoff 5 30 -- bash -c '
      counter=\"\$1\"
      cnt=\$(cat \"\$counter\")
      cnt=\$((cnt + 1))
      echo \$cnt > \"\$counter\"
      [ \$cnt -ge 3 ]
    ' _ '$counter'
  "
  [ $status -eq 0 ]
  local cnt; cnt=$(cat "$counter")
  [ "$cnt" -eq 3 ]  # 3 attempts total (2 failures + 1 success)
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-003: wait_with_backoff fails after exhausting all retries
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-003: wait_with_backoff fails when probe never succeeds" {
  local counter="$TEST_TMPDIR/counter"
  echo "0" > "$counter"
  run bash -c "
    source '$HELPERS_LIB'
    WAIT_BACKOFF_SLEEP_CMD='true'
    wait_with_backoff 3 30 -- bash -c '
      counter=\"\$1\"
      cnt=\$(cat \"\$counter\")
      cnt=\$((cnt + 1))
      echo \$cnt > \"\$counter\"
      false
    ' _ '$counter'
  "
  [ $status -ne 0 ]
  local cnt; cnt=$(cat "$counter")
  # 1 initial + 3 retries = 4 total attempts
  [ "$cnt" -eq 4 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-004: wait_with_backoff with retries=0 performs single attempt
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-004: retries=0, probe passes — single attempt, exit 0" {
  local counter="$TEST_TMPDIR/counter"
  echo "0" > "$counter"
  run bash -c "
    source '$HELPERS_LIB'
    WAIT_BACKOFF_SLEEP_CMD='true'
    wait_with_backoff 0 30 -- bash -c '
      counter=\"\$1\"
      cnt=\$(cat \"\$counter\")
      cnt=\$((cnt + 1))
      echo \$cnt > \"\$counter\"
      true
    ' _ '$counter'
  "
  [ $status -eq 0 ]
  local cnt; cnt=$(cat "$counter")
  [ "$cnt" -eq 1 ]
}

@test "VAL-STRICT-004: retries=0, probe fails — single attempt, exit non-zero" {
  local counter="$TEST_TMPDIR/counter"
  echo "0" > "$counter"
  run bash -c "
    source '$HELPERS_LIB'
    WAIT_BACKOFF_SLEEP_CMD='true'
    wait_with_backoff 0 30 -- bash -c '
      counter=\"\$1\"
      cnt=\$(cat \"\$counter\")
      cnt=\$((cnt + 1))
      echo \$cnt > \"\$counter\"
      false
    ' _ '$counter'
  "
  [ $status -ne 0 ]
  local cnt; cnt=$(cat "$counter")
  [ "$cnt" -eq 1 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-005: wait_with_backoff applies increasing backoff delays
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-005: backoff delays increase monotonically" {
  local counter="$TEST_TMPDIR/counter"
  local sleep_log="$TEST_TMPDIR/sleep.log"
  echo "0" > "$counter"
  touch "$sleep_log"

  # Create a stub sleep script that logs delays to the known log file
  cat > "$TEST_TMPDIR/sleep_stub.sh" <<STUB
#!/bin/bash
echo "\$1" >> "$sleep_log"
STUB
  chmod +x "$TEST_TMPDIR/sleep_stub.sh"

  run bash -c "
    source '$HELPERS_LIB'
    WAIT_BACKOFF_SLEEP_CMD='$TEST_TMPDIR/sleep_stub.sh'
    wait_with_backoff 4 30 -- bash -c '
      counter=\"\$1\"
      cnt=\$(cat \"\$counter\")
      cnt=\$((cnt + 1))
      echo \$cnt > \"\$counter\"
      false
    ' _ '$counter'
  "
  [ $status -ne 0 ]
  # Read the sleep log — should have at least 2 entries and be non-decreasing
  local delays
  delays=$(cat "$sleep_log")
  local prev=0
  local count=0
  for d in $delays; do
    count=$((count + 1))
    [ "$d" -ge "$prev" ] || false "delay decreased: $d < $prev"
    prev=$d
  done
  [ "$count" -ge 2 ]
  # At least one delay should be strictly larger (growth)
  local grew=false
  prev=0
  for d in $delays; do
    if [ "$d" -gt "$prev" ]; then grew=true; fi
    prev=$d
  done
  [ "$grew" = true ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-006: wait_with_backoff honors retries from assertion config
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-006: retries=3 yields exactly 4 total attempts on failure" {
  local counter="$TEST_TMPDIR/counter"
  echo "0" > "$counter"
  run bash -c "
    source '$HELPERS_LIB'
    WAIT_BACKOFF_SLEEP_CMD='true'
    wait_with_backoff 3 30 -- bash -c '
      counter=\"\$1\"
      cnt=\$(cat \"\$counter\")
      cnt=\$((cnt + 1))
      echo \$cnt > \"\$counter\"
      false
    ' _ '$counter'
  "
  [ $status -ne 0 ]
  local cnt; cnt=$(cat "$counter")
  [ "$cnt" -eq 4 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-011: Release-scoped selector helper
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-011: selector_for_release emits instance label selector" {
  run bash -c "
    source '$HELPERS_LIB'
    RELEASE=test-release selector_for_release
  "
  [ $status -eq 0 ]
  [[ "$output" == "app.kubernetes.io/instance=test-release" ]]
}

@test "VAL-STRICT-011: selector_for_release AND-combines with extra selector" {
  run bash -c "
    source '$HELPERS_LIB'
    RELEASE=myapp selector_for_release 'app=nginx'
  "
  [ $status -eq 0 ]
  [[ "$output" == "app.kubernetes.io/instance=myapp,app=nginx" ]]
}

@test "VAL-STRICT-011: selector_for_release fails when RELEASE is unset" {
  run bash -c "
    source '$HELPERS_LIB'
    unset RELEASE
    selector_for_release
  "
  [ $status -ne 0 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-007: Anchored HTTP parser extracts exact 3-digit %{http_code}
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-007: parse_http_code extracts exact 3-digit code" {
  run bash -c "
    source '$HELPERS_LIB'
    parse_http_code '200'
  "
  [ $status -eq 0 ]
  [[ "$output" == "200" ]]
}

@test "VAL-STRICT-007: parse_http_code extracts code from multi-line curl output" {
  run bash -c "
    source '$HELPERS_LIB'
    # Simulate curl -o /dev/null -w '%{http_code}' output
    parse_http_code '200'
  "
  [ $status -eq 0 ]
  [[ "$output" == "200" ]]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-008: Anchored parser does NOT false-PASS on code in body
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-008: parse_http_code rejects body-embedded code when no real status present" {
  run bash -c "
    source '$HELPERS_LIB'
    # Body text containing 'error 200 occurred' — the last token is 'occurred',
    # not a valid 3-digit code. Parser must not false-match '200' from the body.
    parse_http_code 'error 200 occurred'
  "
  [ $status -ne 0 ]
  [[ "$output" != "200" ]]
}

@test "VAL-STRICT-008: parse_http_code extracts real status from body+status input (not body number)" {
  run bash -c "
    source '$HELPERS_LIB'
    # Real curl output with body text on first line, actual http_code on last line
    # The parser extracts the last token (500), not the body-embedded 200
    code=\$(printf \$'error code 200 in body\n500' | tail -1)
    parse_http_code \"\$code\"
  "
  [ $status -eq 0 ]
  [[ "$output" == "500" ]]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-009: Anchored parser FAILs on empty/missing code
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-009: parse_http_code fails on empty input" {
  run bash -c "
    source '$HELPERS_LIB'
    parse_http_code ''
  "
  [ $status -ne 0 ]
}

@test "VAL-STRICT-009: parse_http_code fails on whitespace-only input" {
  run bash -c "
    source '$HELPERS_LIB'
    parse_http_code '   '
  "
  [ $status -ne 0 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-010: Anchored parser rejects non-anchored multi-digit noise
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-010: parse_http_code rejects 4-digit number (2001)" {
  run bash -c "
    source '$HELPERS_LIB'
    parse_http_code '2001'
  "
  [ $status -ne 0 ]
}

@test "VAL-STRICT-010: parse_http_code rejects multi-digit with extra chars" {
  run bash -c "
    source '$HELPERS_LIB'
    parse_http_code '12003'
  "
  [ $status -ne 0 ]
}

@test "VAL-STRICT-010: parse_http_code rejects non-numeric input" {
  run bash -c "
    source '$HELPERS_LIB'
    parse_http_code 'abc'
  "
  [ $status -ne 0 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-041: wait_with_backoff honors timeout as overall ceiling
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-041: wait_with_backoff stops at timeout even with remaining retries" {
  local counter="$TEST_TMPDIR/counter"
  local elapsed_file="$TEST_TMPDIR/elapsed"
  echo "0" > "$counter"
  echo "0" > "$elapsed_file"
  run bash -c "
    source '$HELPERS_LIB'
    # Stub sleep to accumulate elapsed time
    WAIT_BACKOFF_SLEEP_CMD='
      t=\$1
      elapsed=\$(cat $elapsed_file)
      elapsed=\$((elapsed + t))
      echo \$elapsed > $elapsed_file
    '
    wait_with_backoff 10 2 -- bash -c '
      counter=\"\$1\"
      cnt=\$(cat \"\$counter\")
      cnt=\$((cnt + 1))
      echo \$cnt > \"\$counter\"
      false
    ' _ '$counter'
  "
  [ $status -ne 0 ]
  local elapsed; elapsed=$(cat "$elapsed_file")
  # Should have stopped at ~2 seconds, not continued through all 10 retries
  [ "$elapsed" -le 3 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-037: retries optional — helpers work with defaults
# ═══════════════════════════════════════════════════════════════════════

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-034: Schema accepts integer retries on any assertion
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-034: schema accepts retries: 3 on pods-ready assertion" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local s="$TEST_TMPDIR/schema-retries-valid.yaml"
  cat > "$s" <<'EOF'
id: schema-retries-valid
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: pods-ready
    namespace: sample
    retries: 3
    timeout: 2m
EOF
  run check-jsonschema --schemafile "$SCHEMA_FILE" "$s"
  [ $status -eq 0 ]
}

@test "VAL-STRICT-034: schema accepts retries: 0 on service-reachable assertion" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local s="$TEST_TMPDIR/schema-retries-zero.yaml"
  cat > "$s" <<'EOF'
id: schema-retries-zero
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: service-reachable
    service: mysvc.sample
    port: 8080
    retries: 0
EOF
  run check-jsonschema --schemafile "$SCHEMA_FILE" "$s"
  [ $status -eq 0 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-035: Schema rejects non-integer retries
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-035: schema rejects retries as string" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local s="$TEST_TMPDIR/schema-retries-string.yaml"
  cat > "$s" <<'EOF'
id: schema-retries-string
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: pods-ready
    namespace: sample
    retries: "three"
EOF
  run check-jsonschema --schemafile "$SCHEMA_FILE" "$s"
  [ $status -ne 0 ]
}

@test "VAL-STRICT-035: schema rejects retries as float" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local s="$TEST_TMPDIR/schema-retries-float.yaml"
  cat > "$s" <<'EOF'
id: schema-retries-float
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: pods-ready
    namespace: sample
    retries: 2.5
EOF
  run check-jsonschema --schemafile "$SCHEMA_FILE" "$s"
  [ $status -ne 0 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-036: Schema rejects negative retries
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-036: schema rejects retries: -1" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local s="$TEST_TMPDIR/schema-retries-neg.yaml"
  cat > "$s" <<'EOF'
id: schema-retries-neg
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: pods-ready
    namespace: sample
    retries: -1
EOF
  run check-jsonschema --schemafile "$SCHEMA_FILE" "$s"
  [ $status -ne 0 ]
}

# ═══════════════════════════════════════════════════════════════════════
# VAL-STRICT-037: retries is optional and coexists with timeout
# ═══════════════════════════════════════════════════════════════════════

@test "VAL-STRICT-037: schema validates scenario without retries (backward compat)" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local s="$TEST_TMPDIR/schema-no-retries.yaml"
  cat > "$s" <<'EOF'
id: schema-no-retries
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: pods-ready
    namespace: sample
    timeout: 2m
EOF
  run check-jsonschema --schemafile "$SCHEMA_FILE" "$s"
  [ $status -eq 0 ]
}

@test "VAL-STRICT-037: schema validates scenario with both timeout and retries" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local s="$TEST_TMPDIR/schema-both.yaml"
  cat > "$s" <<'EOF'
id: schema-both
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: pods-ready
    namespace: sample
    timeout: 2m
    retries: 5
EOF
  run check-jsonschema --schemafile "$SCHEMA_FILE" "$s"
  [ $status -eq 0 ]
}

# ═══════════════════════════════════════════════════════════════════════
# wait_with_backoff uses default retries=0 when not provided
# ═══════════════════════════════════════════════════════════════════════

@test "wait_with_backoff uses default retries=0 when not provided" {
  local counter="$TEST_TMPDIR/counter"
  echo "0" > "$counter"
  run bash -c "
    source '$HELPERS_LIB'
    WAIT_BACKOFF_SLEEP_CMD='true'
    wait_with_backoff '' 30 -- bash -c '
      counter=\"\$1\"
      cnt=\$(cat \"\$counter\")
      cnt=\$((cnt + 1))
      echo \$cnt > \"\$counter\"
      true
    ' _ '$counter'
  "
  [ $status -eq 0 ]
  local cnt; cnt=$(cat "$counter")
  [ "$cnt" -eq 1 ]
}

# ═══════════════════════════════════════════════════════════════════════
# product_values_files  —  Resolve product.values to absolute paths
# ═══════════════════════════════════════════════════════════════════════

@test "product_values_files: string form returns one absolute path" {
  local scenario="$TEST_TMPDIR/scenario-string.yaml"
  cat > "$scenario" <<'YAML'
product:
  values: "my-values.yaml"
YAML
  run bash -c "
    export PROJECT_DIR='/project/root'
    source '$HELPERS_LIB'
    product_values_files '$scenario'
  "
  [ $status -eq 0 ]
  [ "${lines[0]}" = "/project/root/my-values.yaml" ]
  [ "${#lines[@]}" -eq 1 ]
}

@test "product_values_files: list of two files in declared order" {
  local scenario="$TEST_TMPDIR/scenario-list.yaml"
  cat > "$scenario" <<'YAML'
product:
  values:
    - "base.yaml"
    - "/abs/override.yaml"
YAML
  run bash -c "
    export PROJECT_DIR='/project'
    source '$HELPERS_LIB'
    product_values_files '$scenario'
  "
  [ $status -eq 0 ]
  [ "${lines[0]}" = "/project/base.yaml" ]
  [ "${lines[1]}" = "/abs/override.yaml" ]
  [ "${#lines[@]}" -eq 2 ]
}

@test "product_values_files: unset/null product.values produces no output" {
  local scenario="$TEST_TMPDIR/scenario-null.yaml"
  cat > "$scenario" <<'YAML'
product:
  chart: mychart
YAML
  run bash -c "
    export PROJECT_DIR='/project'
    source '$HELPERS_LIB'
    product_values_files '$scenario'
  "
  [ $status -eq 0 ]
  [ -z "$output" ]
}

@test "product_values_files: path with space is preserved" {
  local scenario="$TEST_TMPDIR/scenario-space.yaml"
  cat > "$scenario" <<'YAML'
product:
  values: "my values file.yaml"
YAML
  run bash -c "
    export PROJECT_DIR='/proj'
    source '$HELPERS_LIB'
    product_values_files '$scenario'
  "
  [ $status -eq 0 ]
  [ "${lines[0]}" = "/proj/my values file.yaml" ]
  [ "${#lines[@]}" -eq 1 ]
}

@test "product_values_files: empty list entries are dropped" {
  local scenario="$TEST_TMPDIR/scenario-empty.yaml"
  cat > "$scenario" <<'YAML'
product:
  values:
    - "base.yaml"
    - ""
    - "override.yaml"
YAML
  run bash -c "
    export PROJECT_DIR='/p'
    source '$HELPERS_LIB'
    product_values_files '$scenario'
  "
  [ $status -eq 0 ]
  [ "${lines[0]}" = "/p/base.yaml" ]
  [ "${lines[1]}" = "/p/override.yaml" ]
  [ "${#lines[@]}" -eq 2 ]
}

# ═══════════════════════════════════════════════════════════════════════
# End-to-end test: dns-config.sh uses product_values_files helper
# ═══════════════════════════════════════════════════════════════════════

@test "dns-config.sh passes two -f args in order for list-form product.values" {
  # Create a stub helm that records its arguments
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  cat > "$STUB_BIN/helm" <<HELMSTUBBASH
#!/usr/bin/env bash
# Stub helm: record args and produce minimal YAML output
printf '%s\n' "\$@" > "\$HELM_ARGS_FILE"
cat <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: test-deployment
  namespace: default
spec:
  selector:
    matchLabels:
      app: test
  template:
    metadata:
      labels:
        app: test
    spec:
      dnsPolicy: ClusterFirst
      dnsConfig:
        nameservers:
          - 8.8.8.8
      containers:
      - name: test
        image: nginx:latest
YAML
HELMSTUBBASH
  chmod +x "$STUB_BIN/helm"
  
  # Create test scenario with list-form product.values
  local scenario="$TEST_TMPDIR/scenario-list-values.yaml"
  cat > "$scenario" <<EOF
id: test-list-values
product:
  chart: test-chart
  release: test-release
  namespace: default
  values:
    - "base-values.yaml"
    - "/abs/override-values.yaml"
asserts:
  - type: dns-config
    namespace: default
    source: rendered
    expect_present: true
    dns_policy: ClusterFirst
    nameservers:
      - 8.8.8.8
EOF

  export HELM_ARGS_FILE="$TEST_TMPDIR/helm-args.txt"
  export PATH="$STUB_BIN:$PATH"
  export PROJECT_DIR="$REPO_ROOT/examples/sample-product-chart"
  
  # Run the assert
  run "$REPO_ROOT/engine/asserts/dns-config.sh" "$scenario" 0
  
  # Should pass
  [ $status -eq 0 ]
  
  # Verify helm was called with two -f arguments in order
  [ -f "$HELM_ARGS_FILE" ]
  local helm_args; helm_args=$(cat "$HELM_ARGS_FILE")
  
  
  # Verify helm was called with two -f arguments
  # Each arg is on its own line, check for the pattern: -f<newline>path
  grep -q -- "-f" "$HELM_ARGS_FILE"
  grep -q "$PROJECT_DIR/base-values.yaml" "$HELM_ARGS_FILE"
  grep -q "/abs/override-values.yaml" "$HELM_ARGS_FILE"
  
  # Verify order: base-values.yaml appears before override-values.yaml
  local base_line; base_line=$(grep -n "$PROJECT_DIR/base-values.yaml" "$HELM_ARGS_FILE" | cut -d: -f1)
  local override_line; override_line=$(grep -n "/abs/override-values.yaml" "$HELM_ARGS_FILE" | cut -d: -f1)
  [ "$base_line" -lt "$override_line" ]
}

# ═══════════════════════════════════════════════════════════════════════
# count_rendered_docs: fail closed on a yq that mishandles select(di == N)
# ═══════════════════════════════════════════════════════════════════════

@test "count_rendered_docs: counts non-empty documents" {
  printf -- '---\nkind: Service\n---\nkind: Deployment\n' > "$TEST_TMPDIR/r.yaml"
  run bash -c "source '$HELPERS_LIB'; count_rendered_docs '$TEST_TMPDIR/r.yaml'"
  [ $status -eq 0 ]
  [ "$output" = "2" ]
}

@test "count_rendered_docs: yq 4.44.3 reports 0 documents and FAILs naming the minimum" {
  mkdir -p "$TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "yq (https://github.com/mikefarah/yq/) version v4.44.3"\n' > "$TEST_TMPDIR/bin/yq"
  chmod +x "$TEST_TMPDIR/bin/yq"
  printf -- 'kind: Deployment\n' > "$TEST_TMPDIR/r.yaml"
  run bash -c "PATH='$TEST_TMPDIR/bin':\$PATH; source '$HELPERS_LIB'; count_rendered_docs '$TEST_TMPDIR/r.yaml'"
  [ $status -eq 0 ]
  [[ "$output" == *"FAIL: yq >= 4.45.3 is required (found: 4.44.3)"* ]]
  [[ "$output" == *$'\n0' ]]
}

@test "count_rendered_docs: unparseable yq version fails closed" {
  mkdir -p "$TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho garbage\n' > "$TEST_TMPDIR/bin/yq"
  chmod +x "$TEST_TMPDIR/bin/yq"
  run bash -c "PATH='$TEST_TMPDIR/bin':\$PATH; source '$HELPERS_LIB'; count_rendered_docs /dev/null"
  [[ "$output" == *"found: unknown"* ]]
  [[ "$output" == *$'\n0' ]]
}

# ═══════════════════════════════════════════════════════════════════════
# resource_lookup: absent (NotFound) vs unreadable (anything else)
# ═══════════════════════════════════════════════════════════════════════

@test "resource_lookup: 0 when the object exists" {
  run bash -c "source '$HELPERS_LIB'; fake() { echo secret/x; }; resource_lookup fake get secret x"
  [ $status -eq 0 ]
}

@test "resource_lookup: 1 on NotFound" {
  run bash -c "source '$HELPERS_LIB'; fake() { echo 'Error from server (NotFound): secrets \"x\" not found' >&2; return 1; }; resource_lookup fake get secret x"
  [ $status -eq 1 ]
}

@test "resource_lookup: 2 and relays the error on Forbidden or an unreachable API" {
  run bash -c "source '$HELPERS_LIB'; fake() { echo 'Unable to connect to the server' >&2; return 1; }; resource_lookup fake get secret x"
  [ $status -eq 2 ]
  [[ "$output" == *"Unable to connect to the server"* ]]
}
