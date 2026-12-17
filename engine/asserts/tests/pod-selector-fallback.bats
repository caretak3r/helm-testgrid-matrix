#!/usr/bin/env bats
# pod-selector-fallback.bats — release_pod_selectors and pods-ready when the
# chart does not label its pods with app.kubernetes.io/instance.
#
# kubectl is a stub that reads $PODS (one "<pod> <k=v,k=v> <ns> <owner>" per
# line; owner is "<Kind>/<name>" or "-") and answers `get pods -n <ns> -l
# <selector>` from it. It reads $RS (one "<ns> <replicaset> <deployment>" per
# line) for `get rs`. helm is a stub that prints $MANIFEST for `get manifest`
# and logs every call to $HELM_LOG.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/psf-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH:/opt/homebrew/bin:/usr/local/bin"
  export PODS="$TEST_TMPDIR/pods.txt" RS="$TEST_TMPDIR/rs.txt" MANIFEST="$TEST_TMPDIR/manifest.yaml" HELM_LOG="$TEST_TMPDIR/helm.log"
  export WAIT_BACKOFF_SLEEP_CMD=true
  : > "$PODS"; : > "$RS"; : > "$MANIFEST"; : > "$HELM_LOG"
  unset KUBE_CONTEXT RELEASE

  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
if [ -n "${KUBECTL_FAIL_FIRST:-}" ] && [ ! -e "$KUBECTL_FAIL_FIRST" ]; then
  : > "$KUBECTL_FAIL_FIRST"
  echo "error: couldn't get current server API group list" >&2
  exit 1
fi
sel=""; mode=table; want_ns=""; res=pods
while [ $# -gt 0 ]; do
  case "$1" in
    -l) sel="$2"; shift ;;
    -n) want_ns="$2"; shift ;;
    rs) res=rs ;;
    -o) case "$2" in name) mode=name ;; json) mode=json ;; jsonpath*) mode=ready ;; esac; shift ;;
    --no-headers) mode=table ;;
  esac
  shift
done
owner_ref() { jq -nc --arg k "${1%%/*}" --arg n "${1#*/}" 'if $k == "-" then [] else [{kind: $k, name: $n, controller: true}] end'; }
if [ "$res" = rs ]; then
  while read -r rns rsname dep; do
    [ "$rns" = "$want_ns" ] || continue
    jq -nc --arg n "$rsname" --argjson o "$(owner_ref "Deployment/$dep")" '{metadata: {name: $n, ownerReferences: $o}}'
  done < "$RS" | jq -sc '{items: .}'
  exit 0
fi
items=""
while read -r pod labels pns owner; do
  [ -n "$pod" ] || continue
  [ "${pns:-ns}" = "$want_ns" ] || continue
  ok=1
  IFS=, read -ra want <<< "$sel"
  for kv in "${want[@]}"; do
    case ",$labels," in *",$kv,"*) ;; *) ok=0 ;; esac
  done
  [ "$ok" -eq 1 ] || continue
  case "$mode" in
    name) echo "pod/$pod" ;;
    json) items="$items$(jq -nc --arg p "$pod" --argjson o "$(owner_ref "${owner:--}")" '{metadata: {name: $p, ownerReferences: $o}}')"$'\n' ;;
    ready) echo True ;;
    *) echo "$pod 1/1 Running 0 1m" ;;
  esac
done < "$PODS"
[ "$mode" != json ] || printf '%s' "$items" | jq -sc '{items: .}'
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

# deployment <name> <label-key=value> [kind] [namespace]: append a workload to the manifest.
deployment() {
  local nsline=""
  [ -z "${4:-}" ] || nsline="  namespace: $4\n"
  printf -- '---\n# Source: c/templates/d.yaml\napiVersion: apps/v1\nkind: %s\nmetadata:\n  name: %s\n%bspec:\n  selector:\n    matchLabels:\n      %s: %s\n' \
    "${3:-Deployment}" "$1" "$nsline" "${2%%=*}" "${2#*=}" >> "$MANIFEST"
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
  echo "rel-abc app.kubernetes.io/name=podinfo ns ReplicaSet/rel-podinfo-1" > "$PODS"
  echo "ns rel-podinfo-1 rel-podinfo" > "$RS"
  deployment rel-podinfo app.kubernetes.io/name=podinfo
  run_pods_ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS"* ]]
  [[ "$output" == *"Found 1 release-scoped pod(s)"* ]]
  grep -q "get manifest rel -n ns" "$HELM_LOG"
}

@test "two workloads: pods of both are counted" {
  printf '%s\n' "web-1 app=web ns ReplicaSet/web-1" "db-0 app=db ns StatefulSet/db" > "$PODS"
  echo "ns web-1 web" > "$RS"
  deployment web app=web
  deployment db app=db StatefulSet
  run_pods_ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"Found 2 release-scoped pod(s)"* ]]
}

@test "KUBE_CONTEXT is passed to helm get manifest" {
  echo "rel-abc app=web ns ReplicaSet/web-1" > "$PODS"
  echo "ns web-1 web" > "$RS"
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
  printf '%s\n' "rel-abc app.kubernetes.io/name=podinfo ns ReplicaSet/rel-podinfo-1" \
    "other-xyz app.kubernetes.io/name=other,app.kubernetes.io/instance=other ns ReplicaSet/other-1" > "$PODS"
  echo "ns rel-podinfo-1 rel-podinfo" > "$RS"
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

@test "workload in another namespace: its pods are searched there" {
  echo "web-abc app=web other ReplicaSet/web-1" > "$PODS"
  echo "other web-1 web" > "$RS"
  deployment web app=web Deployment other
  run_pods_ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"Found 1 release-scoped pod(s) (selector=app=web in ns/other)"* ]]
  [[ "$output" == *"PASS: pods Ready in ns/ns (selector=app=web in ns/other)"* ]]
}

@test "pod owned by a ReplicaSet of the release Deployment: counted" {
  echo "web-7d9-xyz app=web ns ReplicaSet/web-7d9" > "$PODS"
  printf '%s\n' "ns web-7d9 web" "ns old-5c4 other" > "$RS"
  deployment web app=web
  run_pods_ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"Found 1 release-scoped pod(s)"* ]]
}

@test "second release of the same chart: its pod matches the selector, FAIL names the owner" {
  printf '%s\n' "rel-abc app.kubernetes.io/name=podinfo ns ReplicaSet/rel-podinfo-1" \
    "rel2-xyz app.kubernetes.io/name=podinfo ns ReplicaSet/rel2-podinfo-1" > "$PODS"
  printf '%s\n' "ns rel-podinfo-1 rel-podinfo" "ns rel2-podinfo-1 rel2-podinfo" > "$RS"
  deployment rel-podinfo app.kubernetes.io/name=podinfo
  run_pods_ready
  [ "$status" -ne 0 ]
  [[ "$output" == *"pods of another owner match selector 'app.kubernetes.io/name=podinfo' in ns/ns (rel2-xyz owned by ReplicaSet/rel2-podinfo-1); set an explicit pod selector in the scenario"* ]]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  [[ "$output" != *"0 release pods exist"* ]]
}

@test "StatefulSet selector: a pod with no controller owner is refused" {
  printf '%s\n' "db-0 app=db ns StatefulSet/db" "stray app=db ns -" > "$PODS"
  deployment db app=db StatefulSet
  run_pods_ready
  [ "$status" -ne 0 ]
  [[ "$output" == *"(stray owned by none)"* ]]
}

@test "explicit assert selector: pods of another owner are not checked" {
  echo "rel2-xyz app=web ns ReplicaSet/rel2-1" > "$PODS"
  deployment web app=web
  scenario
  echo '    selector: "app=web"' >> "$TEST_TMPDIR/s.yaml"
  run "$ASSERTS_DIR/pods-ready.sh" "$TEST_TMPDIR/s.yaml" 0
  [ "$status" -eq 0 ]
  [ ! -s "$HELM_LOG" ]
}

@test "release_pod_selectors: pod of another owner returns 2, no selector found returns 1" {
  source "$ASSERTS_DIR/lib/assert-helpers.sh"
  export RELEASE=rel
  deployment web app=web
  echo "stray app=web ns ReplicaSet/other-1" > "$PODS"
  echo "ns web-1 web" > "$RS"
  rc=0; release_pod_selectors ns >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
  : > "$PODS"
  rc=0; release_pod_selectors ns >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
}
