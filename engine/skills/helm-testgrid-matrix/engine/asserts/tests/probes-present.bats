#!/usr/bin/env bats
# probes-present.bats — live mode must evaluate StatefulSet and DaemonSet
# workloads, not only Deployments. kubectl is stubbed; the stub honours the
# resource list in `kubectl get <kinds>` so a Deployment-only query cannot
# see StatefulSets.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/probes-present-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH:/opt/homebrew/bin:/usr/local/bin"
  export LIVE_YAML="$TEST_TMPDIR/live.yaml"
  cat > "$STUB_BIN/helm" <<'STUB'
#!/usr/bin/env bash
[ -z "${HELM_FAIL:-}" ] || { echo "Error: release: not found" >&2; exit 1; }
printf '%s\n' "${HELM_MANIFEST:-}"
STUB
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
[ -n "${KUBECTL_FAIL:-}" ] && exit 1
[ "$1" = "get" ] || exit 0
# ONLY_MANIFEST=1: the instance-label query finds nothing; `get -f -` (the manifest
# objects) finds the live fixture.
case " $* " in
  *" -f - "*)
    cat > /dev/null
    if [ -n "${ONLY_MANIFEST:-}" ]; then yq -o json '.' "$LIVE_YAML"; else echo '{"items":[]}'; fi
    exit 0 ;;
esac
kinds=""
IFS=, read -ra want <<< "$2"
for k in "${want[@]}"; do
  case "$k" in
    deploy|deployment|deployments) kinds="$kinds Deployment" ;;
    sts|statefulset|statefulsets) kinds="$kinds StatefulSet" ;;
    ds|daemonset|daemonsets) kinds="$kinds DaemonSet" ;;
  esac
done
if [ -n "$kinds" ]; then
  if [ -n "${ONLY_MANIFEST:-}" ]; then echo '{"items":[]}'; exit 0; fi
  KINDS="$kinds" yq -o json '.items |= map(select(.kind as $k | env(KINDS) | contains($k)))' "$LIVE_YAML"
  exit 0
fi
case " $* " in
  *"-o name"*) echo "pod/x-0" ;;
  *jsonpath*) echo "True" ;;
  *--no-headers*) echo "x-0 1/1 Running 0 1m" ;;
  *) echo "NAME READY"; echo "x-0 1/1" ;;
esac
STUB
  chmod +x "$STUB_BIN/kubectl" "$STUB_BIN/helm"
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/probes-present-dummy}" 2>/dev/null || true
}

# workload KIND NAME [with-readiness]: append one item to the live fixture.
workload() {
  local kind="$1" name="$2" probe="${3:-}"
  [ -s "$LIVE_YAML" ] || printf 'items:\n' > "$LIVE_YAML"
  {
    printf '  - kind: %s\n    metadata:\n      name: %s\n' "$kind" "$name"
    printf '    spec:\n      template:\n        spec:\n          containers:\n'
    printf '            - name: app\n'
    if [ -n "$probe" ]; then
      printf '              readinessProbe:\n                tcpSocket:\n                  port: 80\n'
      printf '              livenessProbe:\n                tcpSocket:\n                  port: 80\n'
    fi
  } >> "$LIVE_YAML"
}

run_live() {
  local s="$TEST_TMPDIR/scenario.yaml"
  cat > "$s" <<'EOF2'
id: probes-live
name: probes live
cluster:
  provider: kind
product:
  chart: /nonexistent/chart
  release: rel
  namespace: ns
asserts:
  - type: probes-present
    namespace: ns
    source: live
    expect_present: true
EOF2
  run "$ASSERTS_DIR/probes-present.sh" "$s" 0
}

@test "probes-present live: StatefulSet-only release with probes PASSes and names the StatefulSet" {
  workload StatefulSet db probe
  run_live
  [ "$status" -eq 0 ]
  [[ "$output" == *"StatefulSet/db"* ]]
  [[ "$output" == *"PASS"* ]]
}

@test "probes-present live: StatefulSet without readinessProbe FAILs naming the StatefulSet" {
  workload StatefulSet db
  run_live
  [ "$status" -ne 0 ]
  [[ "$output" == *"StatefulSet/db container/app: missing readinessProbe"* ]]
}

@test "probes-present live: DaemonSet-only release is evaluated" {
  workload DaemonSet agent
  run_live
  [ "$status" -ne 0 ]
  [[ "$output" == *"DaemonSet/agent container/app: missing readinessProbe"* ]]
  [[ "$output" != *"no live workload objects found"* ]]
}

@test "probes-present live: mixed Deployment and StatefulSet are both evaluated" {
  workload Deployment web probe
  workload StatefulSet db
  run_live
  [ "$status" -ne 0 ]
  [[ "$output" == *"StatefulSet/db"*"missing readinessProbe"* ]]
  [[ "$output" != *"Deployment/web container/app: missing"* ]]
}

@test "probes-present live: no workloads at all still FAILs" {
  printf 'items: []\n' > "$LIVE_YAML"
  run_live
  [ "$status" -ne 0 ]
  [[ "$output" == *"no live workload objects found"* ]]
}

@test "probes-present live: kubectl lookup error is a FAIL, not a pass" {
  workload StatefulSet db probe
  KUBECTL_FAIL=1 run_live
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL: live query failed: release_objects deployment,statefulset,daemonset -n ns"* ]]
}

@test "probes-present live: a workload without the instance label is found from the release manifest" {
  workload Deployment plain probe
  HELM_MANIFEST=$'kind: Deployment\nmetadata:\n  name: plain' ONLY_MANIFEST=1 run_live
  [ "$status" -eq 0 ]
  [[ "$output" == *"Deployment/plain"* ]]
  [[ "$output" == *"PASS"* ]]
}

@test "probes-present live: FAILs with the cause when helm cannot read the release" {
  workload Deployment plain probe
  HELM_FAIL=1 run_live
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm get manifest rel -n ns failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects deployment,statefulset,daemonset -n ns"* ]]
}

@test "probes-present live: a fallback pod of another owner FAILs, not 'no release pods'" {
  workload Deployment web probe
  mv "$STUB_BIN/kubectl" "$STUB_BIN/kubectl.base"
  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"app.kubernetes.io/instance=rel -o name"*) exit 0 ;;
  *"-l app=web -o json"*)
    echo '{"items":[{"metadata":{"name":"web-1","ownerReferences":[{"kind":"ReplicaSet","name":"other-rs","controller":true}]}}]}'; exit 0 ;;
  *"get rs "*) echo '{"items":[]}'; exit 0 ;;
esac
exec "$(dirname "$0")/kubectl.base" "$@"
STUB
  printf '#!/usr/bin/env bash\nprintf "kind: Deployment\\nmetadata:\\n  name: web\\nspec:\\n  selector:\\n    matchLabels:\\n      app: web\\n"\n' > "$STUB_BIN/helm"
  chmod +x "$STUB_BIN/kubectl" "$STUB_BIN/helm"
  run_live
  [ "$status" -eq 1 ]
  [[ "$output" == *"pods of another owner match selector 'app=web'"* ]]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" != *"no release pods found"* ]]
}
