#!/usr/bin/env bats
# volume-mounts-each-workload.bats — volume-mounts-present L2 (live, no mountPath
# knob) stats the mounts of EVERY workload, in a pod that the workload owns, once
# per container with -c. kubectl and helm are stubbed.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/volmounts-each-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH:/opt/homebrew/bin:/usr/local/bin"
  export LIVE_YAML="$TEST_TMPDIR/live.yaml"
  export PODS_ND="$TEST_TMPDIR/pods.ndjson"
  export RS_ND="$TEST_TMPDIR/rs.ndjson"
  export EXEC_LOG="$TEST_TMPDIR/exec.log"
  export EXEC_FAIL=""
  printf 'items:\n' > "$LIVE_YAML"
  : > "$PODS_ND"; : > "$RS_ND"; : > "$EXEC_LOG"
  cat > "$STUB_BIN/helm" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "exec" ]; then
  # exec -n NS POD [-c CTR] -- stat PATH ; EXEC_FAIL is "pod:ctr:path" (space separated)
  pod="$4"; ctr=""; shift 4
  [ "$1" != "-c" ] || { ctr="$2"; shift 2; }
  path="$3"
  echo "exec $pod -c ${ctr:-NONE} -- stat $path" >> "$EXEC_LOG"
  case " $EXEC_FAIL " in *" $pod:$ctr:$path "*) exit 1 ;; esac
  exit 0
fi
[ "$1" = "get" ] || exit 0
case "$2" in
  pods)
    sel=""; mode=json
    while [ $# -gt 0 ]; do
      case "$1" in
        -l) sel="$2"; shift ;;
        -o) case "$2" in jsonpath*) mode=run ;; name) mode=name ;; esac; shift ;;
      esac
      shift
    done
    items=$(jq -c --arg sel "$sel" 'select(.metadata.labels as $l
        | ($sel | split(",") | map(split("="))) | all(. as $kv | $l[$kv[0]] == $kv[1]))' "$PODS_ND")
    case "$mode" in
      run) jq -r 'select(.status.phase == "Running") | .metadata.name' <<< "$items" ;;
      name) jq -r '"pod/" + .metadata.name' <<< "$items" ;;
      *) jq -s '{items: .}' <<< "$items" ;;
    esac
    exit 0 ;;
  rs) jq -s '{items: .}' "$RS_ND"; exit 0 ;;
esac
case " $* " in
  *" -f - "*) cat > /dev/null; echo '{"items":[]}' ;;
  *" -o json "*) yq -o json '.' "$LIVE_YAML" ;;
esac
STUB
  chmod +x "$STUB_BIN/helm" "$STUB_BIN/kubectl"
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/volmounts-each-dummy}" 2>/dev/null || true
}

# wl KIND NAME APP CTR:PATH...: add a workload (selector app=APP, none when NO_SELECTOR
# is set) with one emptyDir volume per mount; every CTR:PATH is one mount in container CTR.
wl() {
  local kind="$1" name="$2" app="$3"; shift 3
  local ctrs="" vols="" n=0 ctr path mounts
  for spec in "$@"; do
    ctr="${spec%%:*}"; path="${spec#*:}"; n=$((n + 1))
    vols="${vols}      - name: v$n
        emptyDir: {}
"
    ctrs="${ctrs}      - name: $ctr
        volumeMounts:
        - name: v$n
          mountPath: $path
"
  done
  {
    printf -- '- kind: %s\n  metadata:\n    name: %s\n    namespace: ns\n' "$kind" "$name"
    printf '  spec:\n'
    [ -n "${NO_SELECTOR:-}" ] || printf '    selector:\n      matchLabels:\n        app: %s\n' "$app"
    printf '    template:\n      spec:\n        volumes:\n'
    printf '%s' "$vols" | sed 's/^/  /'
    printf '        containers:\n'
    printf '%s' "$ctrs" | sed 's/^/  /'
  } | sed 's/^/  /' >> "$LIVE_YAML"
}

# pod NAME APP OWNER_KIND OWNER_NAME [PHASE]
pod() {
  jq -nc --arg n "$1" --arg a "$2" --arg k "$3" --arg o "$4" --arg p "${5:-Running}" \
    '{metadata: {name: $n, labels: {app: $a, "app.kubernetes.io/instance": "rel"},
       ownerReferences: [{kind: $k, name: $o, controller: true}]}, status: {phase: $p}}' >> "$PODS_ND"
}

# rs NAME DEPLOYMENT
rs() {
  jq -nc --arg n "$1" --arg d "$2" \
    '{metadata: {name: $n, ownerReferences: [{kind: "Deployment", name: $d, controller: true}]}}' >> "$RS_ND"
}

run_assert() {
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
    source: live
    expect_present: true
EOF2
  run "$ASSERTS_DIR/volume-mounts-present.sh" "$s" 0
}

@test "each workload: a failing mount of the StatefulSet FAILs although the Deployment mount passes" {
  wl Deployment dep web app:/a
  wl StatefulSet sts db app:/b
  pod dep-x web ReplicaSet dep-rs; rs dep-rs dep
  pod sts-0 db StatefulSet sts
  EXEC_FAIL="sts-0:app:/b"
  run_assert
  [ "$status" -ne 0 ]
  [[ "$output" == *"StatefulSet/sts pod sts-0 container app: mountPath /b not accessible"* ]]
  [[ "$output" == *"FAIL: 1 mountPath(s) not accessible in-container"* ]]
  [[ "$output" != *"PASS"* ]]
}

@test "each workload: every workload pod is stat-checked once per mount with -c" {
  wl Deployment dep web app:/a
  wl StatefulSet sts db app:/b
  pod dep-x web ReplicaSet dep-rs; rs dep-rs dep
  pod sts-0 db StatefulSet sts
  run_assert
  [ "$status" -eq 0 ]
  [[ "$output" == *"Selected pod for Deployment/dep: dep-x"* ]]
  [[ "$output" == *"Selected pod for StatefulSet/sts: sts-0"* ]]
  [[ "$output" == *"PASS: all volumeMount paths verified in-container"* ]]
  [ "$(wc -l < "$EXEC_LOG" | tr -d ' ')" = "2" ]
  grep -Fxq 'exec dep-x -c app -- stat /a' "$EXEC_LOG"
  grep -Fxq 'exec sts-0 -c app -- stat /b' "$EXEC_LOG"
}

@test "each workload: workloads with identical matchLabels do not share a pod" {
  wl Deployment dep web app:/a
  wl StatefulSet sts web app:/b
  pod dep-x web ReplicaSet dep-rs; rs dep-rs dep
  pod sts-0 web StatefulSet sts
  run_assert
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$EXEC_LOG" | tr -d ' ')" = "2" ]
  grep -Fxq 'exec dep-x -c app -- stat /a' "$EXEC_LOG"
  grep -Fxq 'exec sts-0 -c app -- stat /b' "$EXEC_LOG"
}

@test "each workload: two Deployments with identical matchLabels use the pods of their own ReplicaSet" {
  wl Deployment d1 web app:/a
  wl Deployment d2 web app:/b
  pod p2 web ReplicaSet rs2; rs rs2 d2
  pod p1 web ReplicaSet rs1; rs rs1 d1
  run_assert
  [ "$status" -eq 0 ]
  grep -Fxq 'exec p1 -c app -- stat /a' "$EXEC_LOG"
  grep -Fxq 'exec p2 -c app -- stat /b' "$EXEC_LOG"
  [ "$(wc -l < "$EXEC_LOG" | tr -d ' ')" = "2" ]
}

@test "each workload: the mount of a second container is stat-checked with its own -c" {
  wl Deployment dep web app:/a side:/s
  pod dep-x web ReplicaSet dep-rs; rs dep-rs dep
  EXEC_FAIL="dep-x:side:/s"
  run_assert
  [ "$status" -ne 0 ]
  grep -Fxq 'exec dep-x -c app -- stat /a' "$EXEC_LOG"
  grep -Fxq 'exec dep-x -c side -- stat /s' "$EXEC_LOG"
  [[ "$output" == *"Deployment/dep pod dep-x container side: mountPath /s not accessible"* ]]
}

@test "each workload: a workload without a Running pod FAILs naming it" {
  wl Deployment dep web app:/a
  wl StatefulSet sts db app:/b
  pod dep-x web ReplicaSet dep-rs; rs dep-rs dep
  pod sts-0 db StatefulSet sts Pending
  run_assert
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL: no Running pod found for StatefulSet/sts in ns/ns"* ]]
  [[ "$output" != *"PASS"* ]]
}

@test "each workload: a Running pod of another owner is not used" {
  wl StatefulSet sts db app:/b
  pod other-0 db StatefulSet other
  run_assert
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL: no Running pod found for StatefulSet/sts in ns/ns"* ]]
  [ ! -s "$EXEC_LOG" ]
}

@test "each workload: a workload without matchLabels FAILs naming it" {
  NO_SELECTOR=1 wl StatefulSet sts db app:/b
  pod sts-0 db StatefulSet sts
  run_assert
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL: StatefulSet/sts has no spec.selector.matchLabels"* ]]
  [ ! -s "$EXEC_LOG" ]
}
