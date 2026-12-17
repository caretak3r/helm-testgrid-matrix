#!/usr/bin/env bats
# pod-selector-fallback.bats — release_pod_selectors and pods-ready when the
# chart does not label its pods with app.kubernetes.io/instance.
#
# kubectl is a stub that reads $PODS (one "<pod> <k=v,k=v>" per line) and
# answers `get pods -l <selector>` from it. helm is a stub that prints
# $MANIFEST for `get manifest` and logs every call to $HELM_LOG.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/psf-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH:/opt/homebrew/bin:/usr/local/bin"
  export PODS="$TEST_TMPDIR/pods.txt" MANIFEST="$TEST_TMPDIR/manifest.yaml" HELM_LOG="$TEST_TMPDIR/helm.log"
  export WAIT_BACKOFF_SLEEP_CMD=true
  : > "$PODS"; : > "$MANIFEST"; : > "$HELM_LOG"
  unset KUBE_CONTEXT RELEASE

  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
if [ -n "${KUBECTL_FAIL_FIRST:-}" ] && [ ! -e "$KUBECTL_FAIL_FIRST" ]; then
  : > "$KUBECTL_FAIL_FIRST"
  echo "error: couldn't get current server API group list" >&2
  exit 1
fi
sel=""; mode=table
while [ $# -gt 0 ]; do
  case "$1" in
    -l) sel="$2"; shift ;;
    -o) case "$2" in name) mode=name ;; jsonpath*) mode=ready ;; esac; shift ;;
    --no-headers) mode=table ;;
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
    name) echo "pod/$pod" ;;
    ready) echo True ;;
    *) echo "$pod 1/1 Running 0 1m" ;;
  esac
done < "$PODS"
STUB
  cat > "$STUB_BIN/helm" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$HELM_LOG"
[ -z "${HELM_FAIL:-}" ] || { echo "Error: release: not found" >&2; exit 1; }
cat "$MANIFEST"
STUB
  chmod +x "$STUB_BIN/kubectl" "$STUB_BIN/helm"
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/psf-dummy}" 2>/dev/null || true
}

# deployment <name> <label-key=value> [kind]: append a workload to the manifest.
deployment() {
  printf -- '---\n# Source: c/templates/d.yaml\napiVersion: apps/v1\nkind: %s\nmetadata:\n  name: %s\nspec:\n  selector:\n    matchLabels:\n      %s: %s\n' \
    "${3:-Deployment}" "$1" "${2%%=*}" "${2#*=}" >> "$MANIFEST"
}

scenario() {
  cat > "$TEST_TMPDIR/s.yaml" <<EOF
id: psf
cluster:
  provider: kind
product:
  chart: chart
  release: rel
  namespace: ns
asserts:
  - type: pods-ready
    namespace: ns
    timeout: 5s
    retries: 0
EOF
}

run_pods_ready() {
  scenario
  run "$ASSERTS_DIR/pods-ready.sh" "$TEST_TMPDIR/s.yaml" 0
}

@test "instance label present: used, helm get manifest is not called" {
  echo "rel-abc app.kubernetes.io/instance=rel,app.kubernetes.io/name=podinfo" > "$PODS"
  deployment podinfo app.kubernetes.io/name=podinfo
  run_pods_ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"Found 1 release-scoped pod(s)"* ]]
  [ ! -s "$HELM_LOG" ]
}

@test "no instance label: pods come from the Deployment matchLabels" {
  echo "rel-abc app.kubernetes.io/name=podinfo" > "$PODS"
  deployment rel-podinfo app.kubernetes.io/name=podinfo
  run_pods_ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS"* ]]
  [[ "$output" == *"Found 1 release-scoped pod(s)"* ]]
  grep -q "get manifest rel -n ns" "$HELM_LOG"
}

@test "two workloads: pods of both are counted" {
  printf '%s\n' "web-1 app=web" "db-0 app=db" > "$PODS"
  deployment web app=web
  deployment db app=db StatefulSet
  run_pods_ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"Found 2 release-scoped pod(s)"* ]]
}

@test "KUBE_CONTEXT is passed to helm get manifest" {
  echo "rel-abc app=web" > "$PODS"
  deployment web app=web
  KUBE_CONTEXT=kind-x run_pods_ready
  [ "$status" -eq 0 ]
  grep -q -- "--kube-context kind-x get manifest" "$HELM_LOG"
}

@test "both selectors find nothing: FAIL names both selectors" {
  deployment rel-podinfo app.kubernetes.io/name=podinfo
  run_pods_ready
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL"* ]]
  [[ "$output" == *"app.kubernetes.io/instance=rel"* ]]
  [[ "$output" == *"app.kubernetes.io/name=podinfo"* ]]
}

@test "a pod of another release is not counted" {
  printf '%s\n' "rel-abc app.kubernetes.io/name=podinfo" \
    "other-xyz app.kubernetes.io/name=other,app.kubernetes.io/instance=other" > "$PODS"
  deployment rel-podinfo app.kubernetes.io/name=podinfo
  run_pods_ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"Found 1 release-scoped pod(s)"* ]]
}

@test "explicit assert selector wins and skips the fallback" {
  echo "rel-abc app=web" > "$PODS"
  deployment web app=web
  scenario
  echo '    selector: "app=nope"' >> "$TEST_TMPDIR/s.yaml"
  run "$ASSERTS_DIR/pods-ready.sh" "$TEST_TMPDIR/s.yaml" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"selector 'app=nope'"* ]]
  [ ! -s "$HELM_LOG" ]
}

@test "helm get manifest fails: FAIL, only the default selector was tried" {
  echo "rel-abc app=web" > "$PODS"
  HELM_FAIL=1 run_pods_ready
  [ "$status" -ne 0 ]
  [[ "$output" == *"no release pods in ns/ns; tried selectors: 'app.kubernetes.io/instance=rel' ("* ]]
  [[ "$output" == *"FAIL"* ]]
}

@test "workload with only matchExpressions: no selector built, FAIL" {
  echo "rel-abc app=web" > "$PODS"
  printf -- '---\nkind: Deployment\nmetadata:\n  name: web\nspec:\n  selector:\n    matchExpressions:\n      - {key: app, operator: In, values: [web]}\n' > "$MANIFEST"
  run_pods_ready
  [ "$status" -ne 0 ]
  [[ "$output" == *"tried selectors: 'app.kubernetes.io/instance=rel' ("* ]]
  [[ "$output" == *"FAIL"* ]]
}

@test "first kubectl get pods fails with an API error: counted as no pods, FAIL" {
  echo "rel-abc app.kubernetes.io/instance=rel" > "$PODS"
  KUBECTL_FAIL_FIRST="$TEST_TMPDIR/failed" run_pods_ready
  [ "$status" -ne 0 ]
  [[ "$output" == *"no release pods in ns/ns"* ]]
  [[ "$output" == *"FAIL"* ]]
}
