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
  export PODS="$TEST_TMPDIR/pods.txt"
  echo "x-0 app.kubernetes.io/instance=rel,app=web" > "$PODS"
  : > "$RENDERED_YAML"
  cat > "$STUB_BIN/helm" <<'STUB'
#!/usr/bin/env bash
[ -z "${HELM_FAIL:-}" ] || { echo "Error: release: not found" >&2; exit 1; }
cat "$RENDERED_YAML"
STUB
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "get" ] || exit 0
if [ "$2" = "pods" ]; then
  # answer from $PODS ("<pod> <k=v,k=v>" per line); -l is an AND of its pairs
  sel=""; mode=name
  while [ $# -gt 0 ]; do
    case "$1" in
      -l) sel="$2"; shift ;;
      -o) case "$2" in jsonpath*) mode=run ;; json) mode=json ;; esac; shift ;;
    esac
    shift
  done
  while read -r pod labels; do
    [ -n "$pod" ] || continue
    ok=1
    IFS=, read -ra want <<< "$sel"
    for kv in "${want[@]}"; do
      case ",$labels," in *",$kv,"*) ;; *) ok=0 ;; esac
    done
    [ "$ok" -eq 1 ] || continue
    case "$mode" in
      run) echo "$pod" ;;
      json) echo "{\"items\":[{\"metadata\":{\"name\":\"$pod\",\"ownerReferences\":[{\"kind\":\"StatefulSet\",\"name\":\"w\",\"controller\":true}]},\"status\":{\"phase\":\"Running\"}}]}" ;;
      *) echo "pod/$pod" ;;
    esac
  done < "$PODS"
  exit 0
fi
# ONLY_MANIFEST=1: the instance-label query finds nothing; `get -f -` (the manifest
# objects) finds the live fixture.
case " $* " in
  *" -f - "*)
    cat > /dev/null
    if [ -n "${ONLY_MANIFEST:-}" ]; then yq -o json '.' "$LIVE_YAML"; else echo '{"items":[]}'; fi
    ;;
  *" -o json "*)
    kinds=""
    IFS=, read -ra want <<< "$2"
    for k in "${want[@]}"; do
      case "$k" in
        deploy|deployment|deployments) kinds="$kinds Deployment" ;;
        sts|statefulset|statefulsets) kinds="$kinds StatefulSet" ;;
        ds|daemonset|daemonsets) kinds="$kinds DaemonSet" ;;
      esac
    done
    [ -n "$kinds" ] || exit 0
    if [ -n "${ONLY_MANIFEST:-}" ]; then echo '{"items":[]}'; exit 0; fi
    KINDS="$kinds" yq -o json '.items |= map(select(.kind as $k | env(KINDS) | contains($k)))' "$LIVE_YAML"
    ;;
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
  printf 'kind: %s\nmetadata:\n  name: w\n  namespace: ns\nspec:\n  selector:\n    matchLabels:\n      app: web\n' "$kind"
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
  [ -z "${MOUNT_KNOB:-}" ] || echo "    mountPath: $MOUNT_KNOB" >> "$s"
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

@test "volume-mounts-present live: a workload without the instance label is found from the release manifest" {
  live_items StatefulSet data data
  printf 'kind: StatefulSet\nmetadata:\n  name: w\nspec: {}\n' > "$RENDERED_YAML"
  ONLY_MANIFEST=1 run_assert live
  [ "$status" -eq 0 ]
  [[ "$output" == *"StatefulSet/w"* ]]
  [[ "$output" == *"PASS"* ]]
}

@test "volume-mounts-present live: FAILs with the cause when helm cannot read the release" {
  live_items StatefulSet data data
  HELM_FAIL=1 run_assert live
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm get manifest rel -n ns failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects deployment,statefulset,daemonset -n ns"* ]]
}

@test "volume-mounts-present live: a manifest workload of another namespace is not checked" {
  { printf 'items:\n'; doc StatefulSet data data | sed 's/^/    /;1s/^    /  - /'; } | sed 's/namespace: ns/namespace: other/' > "$LIVE_YAML"
  printf 'kind: StatefulSet\nmetadata:\n  name: w\n  namespace: other\nspec: {}\n' > "$RENDERED_YAML"
  ONLY_MANIFEST=1 run_assert live
  [ "$status" -ne 0 ]
  [[ "$output" == *"no live workload objects found"* ]]
}

@test "volume-mounts-present live: a pod without the instance label is found by workload matchLabels" {
  live_items StatefulSet data data
  echo "w-abc app=web" > "$PODS"
  run_assert live
  [ "$status" -eq 0 ]
  [[ "$output" == *"Selected pod for StatefulSet/w: w-abc"* ]]
}

@test "volume-mounts-present live: mountPath knob: a fallback pod of another owner FAILs, not 'no Running pod'" {
  live_items StatefulSet data data
  echo "w-abc app=web" > "$PODS"
  printf 'kind: Deployment\nmetadata:\n  name: w\nspec:\n  selector:\n    matchLabels:\n      app: web\n' > "$RENDERED_YAML"
  MOUNT_KNOB=/data run_assert live
  [ "$status" -eq 1 ]
  [[ "$output" == *"pods of another owner match selector 'app=web'"* ]]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" != *"no Running pod found"* ]]
}
