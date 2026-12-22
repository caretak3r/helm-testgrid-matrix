#!/usr/bin/env bats
# named-asserts.bats — Tests for optional per-assert `name` field.
#
# Covers:
#   - Named smoke-script asserts produce `name:` in result.yaml
#   - Log files use assert-<i>-<name>.log
#   - Scripts see ASSERT_NAME env var
#   - Unnamed asserts produce no `name:` line (backward compat)
#   - Invalid names (paths, special chars) → FAIL with no file outside LOG_DIR
#   - Schema accepts valid names, rejects invalid ones

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ENGINE_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"
  export ENGINE_DIR

  WORK_DIR="$(mktemp -d)"
  export REPORTS_DIR="$WORK_DIR/reports"
  mkdir -p "$REPORTS_DIR"

  # Fake scripts dir with stubs
  FAKE_SCRIPTS="$WORK_DIR/scripts"
  mkdir -p "$FAKE_SCRIPTS/lib"

  # Copy run-scenario.sh
  cp "$SCRIPTS_DIR/run-scenario.sh" "$FAKE_SCRIPTS/"
  
  # Symlink lib/
  for f in "$SCRIPTS_DIR/lib/"*; do
    [ -e "$f" ] || continue
    ln -sf "$f" "$FAKE_SCRIPTS/lib/$(basename "$f")"
  done

  # run-scenario.sh resolves ASSERTS_DIR as $SCRIPT_DIR/../asserts
  ln -sf "$ENGINE_DIR/asserts" "$WORK_DIR/asserts"

  # Stub cluster-up.sh and cluster-down.sh (no-ops)
  cat > "$FAKE_SCRIPTS/cluster-up.sh" <<'EOF'
#!/usr/bin/env bash
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
export KUBE_CONTEXT="kind-test"
exit 0
EOF
  chmod +x "$FAKE_SCRIPTS/cluster-up.sh"

  cat > "$FAKE_SCRIPTS/cluster-down.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$FAKE_SCRIPTS/cluster-down.sh"

  # Stub apply-scenario.sh
  cat > "$FAKE_SCRIPTS/apply-scenario.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$FAKE_SCRIPTS/apply-scenario.sh"

  # Create stub kubectl, helm, yq, kind on PATH
  STUB_BIN="$WORK_DIR/bin"
  mkdir -p "$STUB_BIN"
  
  cat > "$STUB_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  config) exit 0 ;;
  get)
    if [[ "$2" == "ns" ]]; then
      exit 1  # namespace doesn't exist
    fi
    exit 0 ;;
  create) exit 0 ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$STUB_BIN/kubectl"
  
  cat > "$STUB_BIN/helm" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$STUB_BIN/helm"
  
  cat > "$STUB_BIN/kind" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$STUB_BIN/kind"

  # yq needs to work for real
  ln -sf "$(command -v yq)" "$STUB_BIN/yq"
  
  export PATH="$STUB_BIN:$PATH"

  # Fake project
  FAKE_PROJECT="$WORK_DIR/project"
  mkdir -p "$FAKE_PROJECT/chart-test/asserts"
  mkdir -p "$FAKE_PROJECT/chart"
  
  cat > "$FAKE_PROJECT/chart/Chart.yaml" <<YAML
apiVersion: v2
name: test-chart
version: 0.1.0
YAML
}

teardown() {
  rm -rf "$WORK_DIR" 2>/dev/null || true
}

# ----------------------------------------------------------------------------
# Test: Named smoke-script asserts → result.yaml has name, logs use name
# ----------------------------------------------------------------------------
@test "named smoke-script asserts produce name in result.yaml and named log files" {
  # Create two smoke scripts: alpha passes, beta fails
  cat > "$FAKE_PROJECT/chart-test/asserts/alpha.sh" <<'SH'
#!/usr/bin/env bash
echo "alpha script ran; ASSERT_NAME=$ASSERT_NAME"
exit 0
SH
  chmod +x "$FAKE_PROJECT/chart-test/asserts/alpha.sh"

  cat > "$FAKE_PROJECT/chart-test/asserts/beta.sh" <<'SH'
#!/usr/bin/env bash
echo "beta script ran; ASSERT_NAME=$ASSERT_NAME"
exit 1
SH
  chmod +x "$FAKE_PROJECT/chart-test/asserts/beta.sh"

  # Scenario with two named smoke-script asserts
  cat > "$FAKE_PROJECT/scenario.yaml" <<YAML
id: test-named
cluster:
  provider: kind
  k8s_version: v1.36.1
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: smoke-script
    name: alpha
    path: chart-test/asserts/alpha.sh
  - type: smoke-script
    name: beta
    path: chart-test/asserts/beta.sh
tags: [test]
mechanisms: [addon:none]
YAML

  cd "$FAKE_SCRIPTS"
  PROJECT_DIR="$FAKE_PROJECT" \
    bash run-scenario.sh "$FAKE_PROJECT/scenario.yaml" || true

  # Find the result dir
  result_dir=$(find "$REPORTS_DIR" -name "scenario-test-named-*" -type d | head -1)
  [ -n "$result_dir" ]
  
  result_yaml="$result_dir/result.yaml"
  [ -f "$result_yaml" ]
  
  # Check result.yaml has name fields
  alpha_name=$(yq '.asserts[0].name' "$result_yaml")
  [ "$alpha_name" = "alpha" ]
  
  beta_name=$(yq '.asserts[1].name' "$result_yaml")
  [ "$beta_name" = "beta" ]
  
  # Check statuses
  alpha_status=$(yq '.asserts[0].status' "$result_yaml")
  [ "$alpha_status" = "PASS" ]
  
  beta_status=$(yq '.asserts[1].status' "$result_yaml")
  [ "$beta_status" = "FAIL" ]
  
  # Check log files use names (run-scenario.sh writes logs to artifacts/logs)
  [ -f "$result_dir/artifacts/logs/assert-0-alpha.log" ]
  [ -f "$result_dir/artifacts/logs/assert-1-beta.log" ]
  
  # Check ASSERT_NAME is in logs
  grep -q "ASSERT_NAME=alpha" "$result_dir/artifacts/logs/assert-0-alpha.log"
  grep -q "ASSERT_NAME=beta" "$result_dir/artifacts/logs/assert-1-beta.log"
}

# ----------------------------------------------------------------------------
# Test: Unnamed assert → no name: line in result.yaml
# ----------------------------------------------------------------------------
@test "unnamed assert produces no name line in result.yaml" {
  cat > "$FAKE_PROJECT/chart-test/asserts/unnamed.sh" <<'SH'
#!/usr/bin/env bash
echo "unnamed script; ASSERT_NAME=$ASSERT_NAME"
exit 0
SH
  chmod +x "$FAKE_PROJECT/chart-test/asserts/unnamed.sh"

  cat > "$FAKE_PROJECT/scenario.yaml" <<YAML
id: test-unnamed
cluster:
  provider: kind
  k8s_version: v1.36.1
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: smoke-script
    path: chart-test/asserts/unnamed.sh
tags: [test]
mechanisms: [addon:none]
YAML

  cd "$FAKE_SCRIPTS"
  PROJECT_DIR="$FAKE_PROJECT" \
    bash run-scenario.sh "$FAKE_PROJECT/scenario.yaml" || true

  result_dir=$(find "$REPORTS_DIR" -name "scenario-test-unnamed-*" -type d | head -1)
  [ -n "$result_dir" ]
  
  result_yaml="$result_dir/result.yaml"
  [ -f "$result_yaml" ]
  
  # Check no name field
  name_line=$(yq '.asserts[0] | has("name")' "$result_yaml")
  [ "$name_line" = "false" ]
  
  # Log file uses type
  [ -f "$result_dir/artifacts/logs/assert-0-smoke-script.log" ]
  
  # ASSERT_NAME is set to type when no name
  grep -q "ASSERT_NAME=smoke-script" "$result_dir/artifacts/logs/assert-0-smoke-script.log"
}

# ----------------------------------------------------------------------------
# Test: Invalid name (path traversal) → FAIL, no file outside LOG_DIR
# ----------------------------------------------------------------------------
@test "invalid assert name with path traversal fails and writes no file outside logs" {
  cat > "$FAKE_PROJECT/scenario.yaml" <<YAML
id: test-invalid
cluster:
  provider: kind
  k8s_version: v1.36.1
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
  - type: smoke-script
    name: ../evil
    path: chart-test/asserts/unused.sh
tags: [test]
mechanisms: [addon:none]
YAML

  cd "$FAKE_SCRIPTS"
  PROJECT_DIR="$FAKE_PROJECT" \
    bash run-scenario.sh "$FAKE_PROJECT/scenario.yaml" || true

  result_dir=$(find "$REPORTS_DIR" -name "scenario-test-invalid-*" -type d | head -1)
  [ -n "$result_dir" ]
  
  result_yaml="$result_dir/result.yaml"
  [ -f "$result_yaml" ]
  
  # Assert should be FAIL
  status=$(yq '.asserts[0].status' "$result_yaml")
  [ "$status" = "FAIL" ]
  
  # Notes should mention invalid name
  notes=$(yq '.asserts[0].notes' "$result_yaml")
  [[ "$notes" =~ "Invalid assert name" ]]
  
  # No file anywhere was built from the invalid name
  [ -z "$(find "$WORK_DIR" -name '*evil*' -print -quit)" ]
}

# ----------------------------------------------------------------------------
# Schema validation tests
# ----------------------------------------------------------------------------
@test "schema accepts valid assert name" {
  if ! command -v uv >/dev/null 2>&1; then
    skip "uv not installed"
  fi
  schema="$ENGINE_DIR/templates/scenario.schema.json"
  
  cat > "$WORK_DIR/valid-name.yaml" <<YAML
id: test-valid-name
cluster:
  provider: kind
  k8s_version: v1.36.1
product:
  chart: /fake/chart
  release: test
  namespace: test
asserts:
  - type: smoke-script
    name: check_api
    path: /fake/script.sh
tags: [test]
mechanisms: [addon:none]
YAML

  uv run --directory "$ENGINE_DIR/testgrid" check-jsonschema \
    --schemafile "$schema" \
    "$WORK_DIR/valid-name.yaml"
}

@test "schema rejects invalid assert name with path" {
  if ! command -v uv >/dev/null 2>&1; then
    skip "uv not installed"
  fi
  schema="$ENGINE_DIR/templates/scenario.schema.json"
  
  cat > "$WORK_DIR/invalid-name.yaml" <<YAML
id: test-invalid-name
cluster:
  provider: kind
  k8s_version: v1.36.1
product:
  chart: /fake/chart
  release: test
  namespace: test
asserts:
  - type: smoke-script
    name: ../bad
    path: /fake/script.sh
tags: [test]
mechanisms: [addon:none]
YAML

  run uv run --directory "$ENGINE_DIR/testgrid" check-jsonschema \
    --schemafile "$schema" \
    "$WORK_DIR/invalid-name.yaml"
  
  [ "$status" -ne 0 ]
}
