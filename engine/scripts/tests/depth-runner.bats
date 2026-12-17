#!/usr/bin/env bats
# depth-runner.bats — run-scenario.sh records the depth that an assert proved.
#
# Covers: smoke-script ASSERTION_DEPTH, no `dynamic` in result.yaml, registry
# ceiling, source: rendered downgrade, and the three live mesh probes.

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

# write_script <name> <body...>: executable consumer script under chart-test/asserts
write_script() {
  local f="$FAKE_PROJECT/chart-test/asserts/$1.sh"
  shift
  printf '#!/usr/bin/env bash\n%s\n' "$*" > "$f"
  chmod +x "$f"
}

# run_scenario <assert yaml lines>: run the stubbed runner, set RESULT
run_scenario() {
  cat > "$FAKE_PROJECT/scenario.yaml" <<YAML
id: test-depth
cluster:
  provider: kind
  k8s_version: v1.36.1
product:
  chart: chart
  release: test-release
  namespace: test-ns
asserts:
$1
tags: [test]
mechanisms: [addon:none]
YAML
  cd "$FAKE_SCRIPTS"
  PROJECT_DIR="$FAKE_PROJECT" bash run-scenario.sh "$FAKE_PROJECT/scenario.yaml" || true
  RESULT=$(find "$REPORTS_DIR" -name "scenario-test-depth-*" -type d | head -1)/result.yaml
  [ -f "$RESULT" ]
}

# depth_of <index>: depth_level of that assert, "" when the key is absent
depth_of() { yq ".asserts[$1].depth_level // \"\"" "$RESULT"; }

SMOKE='  - type: smoke-script
    path: chart-test/asserts/probe.sh'

@test "smoke-script that prints ASSERTION_DEPTH: L3 records depth_level L3" {
  write_script probe 'echo "ASSERTION_DEPTH: L3"'
  run_scenario "$SMOKE"
  [ "$(depth_of 0)" = "L3" ]
}

@test "smoke-script with no depth line records no depth_level and never dynamic" {
  write_script probe 'echo "ran"'
  run_scenario "$SMOKE"
  [ "$(depth_of 0)" = "" ]
  ! grep -q dynamic "$RESULT"
}

@test "smoke-script with a malformed depth line records no depth_level" {
  write_script probe 'echo "ASSERTION_DEPTH: deep"; echo "ASSERTION_DEPTH: L9"'
  run_scenario "$SMOKE"
  [ "$(depth_of 0)" = "" ]
  ! grep -q dynamic "$RESULT"
}

@test "smoke-script that prints ASSERTION_DEPTH: L3 then exits 1 is FAIL and keeps depth_level L3" {
  write_script probe 'echo "ASSERTION_DEPTH: L3"; exit 1'
  run_scenario "$SMOKE"
  [ "$(yq '.asserts[0].status' "$RESULT")" = "FAIL" ]
  [ "$(depth_of 0)" = "L3" ]
}

@test "smoke-script that exits 1 with no depth line is FAIL and records no depth_level" {
  write_script probe 'echo "ran"; exit 1'
  run_scenario "$SMOKE"
  [ "$(yq '.asserts[0].status' "$RESULT")" = "FAIL" ]
  [ "$(depth_of 0)" = "" ]
}

@test "early FAIL for an invalid name on a smoke-script writes no dynamic" {
  run_scenario '  - type: smoke-script
    name: ../evil
    path: chart-test/asserts/probe.sh'
  [ "$(yq '.asserts[0].status' "$RESULT")" = "FAIL" ]
  ! grep -q dynamic "$RESULT"
}

@test "early FAIL for a non-executable dynamic assert writes no dynamic" {
  printf 'my-dyn: dynamic\n' > "$FAKE_PROJECT/chart-test/asserts/registry.yaml"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_PROJECT/chart-test/asserts/my-dyn.sh"
  chmod -x "$FAKE_PROJECT/chart-test/asserts/my-dyn.sh"
  run_scenario '  - type: my-dyn'
  [ "$(yq '.asserts[0].status' "$RESULT")" = "FAIL" ]
  ! grep -q dynamic "$RESULT"
}

@test "assert type with a registry depth keeps that depth" {
  printf 'my-l2: L2\n' > "$FAKE_PROJECT/chart-test/asserts/registry.yaml"
  write_script my-l2 'echo "ran"'
  run_scenario '  - type: my-l2'
  [ "$(depth_of 0)" = "L2" ]
}

@test "assert depth above the registry ceiling is capped and noted" {
  printf 'my-l1: L1\n' > "$FAKE_PROJECT/chart-test/asserts/registry.yaml"
  write_script my-l1 'echo "ASSERTION_DEPTH: L3"'
  run_scenario '  - type: my-l1'
  [ "$(depth_of 0)" = "L1" ]
  yq '.asserts[0].notes' "$RESULT" | grep -q 'claimed depth L3 above registry ceiling L1; recorded L1'
}

@test "L1 assert with source: rendered records L0, with source: both keeps L1" {
  printf 'my-l1: L1\n' > "$FAKE_PROJECT/chart-test/asserts/registry.yaml"
  write_script my-l1 'echo "ran"'
  run_scenario '  - type: my-l1
    source: rendered
  - type: my-l1
    source: both'
  [ "$(depth_of 0)" = "L0" ]
  [ "$(depth_of 1)" = "L1" ]
}

@test "each live mesh probe prints ASSERTION_DEPTH: L3" {
  dir="$ENGINE_DIR/../examples/sample-product-chart/chart-test/assertions"
  for f in istio-ambient-live istio-sidecar-live linkerd-live; do
    grep -qE '^ *echo "ASSERTION_DEPTH: L3"$' "$dir/$f.sh"
  done
}

@test "istio-sidecar-live prints the depth line only when mTLS is confirmed" {
  f="$ENGINE_DIR/../examples/sample-product-chart/chart-test/assertions/istio-sidecar-live.sh"
  grep -B1 'echo "ASSERTION_DEPTH: L3"' "$f" | grep -qF 'if [ "${MTLS_CONFIRMED:-false}" = "true" ]; then'
}
