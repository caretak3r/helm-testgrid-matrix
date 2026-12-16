#!/usr/bin/env bats
# volume-mounts-present.bats — StatefulSet/DaemonSet support. Live mode must
# evaluate all three workload kinds; a StatefulSet mount may be backed by a
# volumeClaimTemplate. kubectl and helm are stubbed.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/volmounts-present-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH:/opt/homebrew/bin:/usr/local/bin"
  export LIVE_YAML="$TEST_TMPDIR/live.yaml"
  export RENDERED_YAML="$TEST_TMPDIR/rendered.yaml"
  cat > "$STUB_BIN/helm" <<'STUB'
#!/usr/bin/env bash
cat "$RENDERED_YAML"
STUB
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "get" ] || exit 0
case " $* " in
  *" -o yaml "*)
    kinds=""
    IFS=, read -ra want <<< "$2"
    for k in "${want[@]}"; do
      case "$k" in
        deploy|deployment|deployments) kinds="$kinds Deployment" ;;
        sts|statefulset|statefulsets) kinds="$kinds StatefulSet" ;;
        ds|daemonset|daemonsets) kinds="$kinds DaemonSet" ;;
      esac
    done
    KINDS="$kinds" yq '.items |= map(select(.kind as $k | env(KINDS) | contains($k)))' "$LIVE_YAML"
    ;;
  *jsonpath*) echo "x-0" ;;
esac
STUB
  chmod +x "$STUB_BIN/helm" "$STUB_BIN/kubectl"
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/volmounts-present-dummy}" 2>/dev/null || true
}

# doc KIND MOUNT_NAME [CLAIM_NAME]: emit a workload doc mounting MOUNT_NAME at /data.
# With CLAIM_NAME the workload declares that volumeClaimTemplate and no pod volumes;
# without it, no volume of any kind is declared.
doc() {
  local kind="$1" mount="$2" claim="${3:-}"
  printf 'kind: %s\nmetadata:\n  name: w\nspec:\n' "$kind"
  if [ -n "$claim" ]; then
    printf '  volumeClaimTemplates:\n    - metadata:\n        name: %s\n' "$claim"
  fi
  printf '  template:\n    spec:\n      containers:\n        - name: app\n'
  printf '          volumeMounts:\n            - name: %s\n              mountPath: /data\n' "$mount"
}

run_assert() {
  local source="$1"
  local s="$TEST_TMPDIR/scenario.yaml"
  cat > "$s" <<EOF2
id: volmounts
name: volmounts
cluster:
  provider: kind
product:
  chart: /nonexistent/chart
  release: rel
  namespace: ns
asserts:
  - type: volume-mounts-present
    namespace: ns
    source: $source
    expect_present: true
EOF2
  run "$ASSERTS_DIR/volume-mounts-present.sh" "$s" 0
}

live_items() { { printf 'items:\n'; doc "$@" | sed 's/^/    /;1s/^    /  - /'; } > "$LIVE_YAML"; }

@test "volume-mounts-present rendered: StatefulSet mount backed by volumeClaimTemplate PASSes" {
  doc StatefulSet data data > "$RENDERED_YAML"
  run_assert rendered
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "volume-mounts-present rendered: StatefulSet mount with a differently named claim template FAILs" {
  doc StatefulSet data other > "$RENDERED_YAML"
  run_assert rendered
  [ "$status" -ne 0 ]
  [[ "$output" == *"StatefulSet/w container/app: volumeMount 'data'"*"no matching volume"* ]]
}

@test "volume-mounts-present rendered: Deployment mount with no volume FAILs" {
  doc Deployment data > "$RENDERED_YAML"
  run_assert rendered
  [ "$status" -ne 0 ]
  [[ "$output" == *"Deployment/w container/app: volumeMount 'data'"*"no matching volume"* ]]
}

@test "volume-mounts-present rendered: Deployment never honours a volumeClaimTemplate" {
  doc Deployment data data > "$RENDERED_YAML"
  run_assert rendered
  [ "$status" -ne 0 ]
}

@test "volume-mounts-present live: StatefulSet-only release is evaluated" {
  live_items StatefulSet data data
  run_assert live
  [ "$status" -eq 0 ]
  [[ "$output" == *"StatefulSet/w"* ]]
  [[ "$output" != *"no live workload objects found"* ]]
}

@test "volume-mounts-present live: StatefulSet with unbacked mount FAILs naming the StatefulSet" {
  live_items StatefulSet data other
  run_assert live
  [ "$status" -ne 0 ]
  [[ "$output" == *"StatefulSet/w container/app: volumeMount 'data'"*"no matching volume"* ]]
}

@test "volume-mounts-present live: DaemonSet-only release is evaluated" {
  live_items DaemonSet data
  run_assert live
  [ "$status" -ne 0 ]
  [[ "$output" == *"DaemonSet/w container/app: volumeMount 'data'"* ]]
  [[ "$output" != *"no live workload objects found"* ]]
}
