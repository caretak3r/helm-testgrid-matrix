#!/usr/bin/env bats
# release-objects.bats — release_manifest and release_objects: find the objects
# of a release when the chart does not set app.kubernetes.io/instance.
#
# kubectl is a stub. `get <kinds> -l <selector> -o json` prints $SEL_REPLY.
# `get -f -` reads manifest documents from stdin and prints each one that has a
# file $LIVE_DIR/<Kind>.<namespace>.<name>.json (the document namespace, else
# the default namespace). A document without a file is NotFound and is left out.
# helm is a stub that prints $MANIFEST for `get manifest`.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
HELPERS_LIB="$REPO_ROOT/engine/asserts/lib/assert-helpers.sh"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/release-objects-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN" "$TEST_TMPDIR/live"
  export PATH="$STUB_BIN:$PATH:/opt/homebrew/bin:/usr/local/bin"
  export LIVE_DIR="$TEST_TMPDIR/live" SEL_REPLY="$TEST_TMPDIR/sel.json"
  export MANIFEST="$TEST_TMPDIR/manifest.yaml"
  export KUBECTL_LOG="$TEST_TMPDIR/kubectl.log" STDIN_LOG="$TEST_TMPDIR/stdin.log"
  export HELM_LOG="$TEST_TMPDIR/helm.log"
  echo '{"apiVersion":"v1","kind":"List","items":[]}' > "$SEL_REPLY"
  : > "$MANIFEST"; : > "$KUBECTL_LOG"; : > "$STDIN_LOG"; : > "$HELM_LOG"
  unset KUBE_CONTEXT KUBECTL_FAIL_SEL KUBECTL_FAIL_FILE HELM_FAIL
  export RELEASE=rel

  cat > "$STUB_BIN/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$KUBECTL_LOG"
mode=sel; ns=default
while [ $# -gt 0 ]; do
  case "$1" in -f) mode=file ;; -n) ns="$2"; shift ;; esac
  shift
done
if [ "$mode" = sel ]; then
  [ -z "${KUBECTL_FAIL_SEL:-}" ] || { echo "error: selector query refused" >&2; exit 1; }
  cat "$SEL_REPLY"
  exit 0
fi
[ -z "${KUBECTL_FAIL_FILE:-}" ] || { echo "error: file query refused" >&2; exit 1; }
docs=$(cat)
printf '%s\n' "$docs" >> "$STDIN_LOG"
printf '%s\n' "$docs" | jq -c '.' | while IFS= read -r doc; do
  f="$LIVE_DIR/$(jq -r --arg ns "$ns" '.kind + "." + (.metadata.namespace // $ns) + "." + .metadata.name' <<< "$doc").json"
  [ ! -f "$f" ] || cat "$f"
done | jq -s 'if length == 0 then empty
              elif length == 1 then .[0]
              else {apiVersion: "v1", kind: "List", items: .} end'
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
  rm -rf "${TEST_TMPDIR:-/tmp/release-objects-dummy}" 2>/dev/null || true
}

# live <Kind> <ns> <name> [labels-json] — an object that exists in the cluster.
live() {
  jq -nc --arg k "$1" --arg ns "$2" --arg n "$3" --argjson l "${4:-null}" \
    '{apiVersion: "v1", kind: $k, metadata: ({name: $n, namespace: $ns}
      + (if $l then {labels: $l} else {} end))}' > "$LIVE_DIR/$1.$2.$3.json"
}

# selector_returns <file...> — what the selector query prints.
selector_returns() {
  jq -sc '{apiVersion: "v1", kind: "List", items: .}' "$@" > "$SEL_REPLY"
}

# call <args...> — run release_objects; stdout in $TEST_TMPDIR/out, stderr in err.
call() {
  run bash -c "set -euo pipefail; source '$HELPERS_LIB'; release_objects \"\$@\" > '$TEST_TMPDIR/out' 2> '$TEST_TMPDIR/err'" _ "$@"
}

names() { jq -r '[.items[] | .kind + "/" + (.metadata.namespace // "") + "/" + .metadata.name] | sort | join(" ")' "$TEST_TMPDIR/out"; }

dep_manifest() {
  cat > "$MANIFEST" <<EOF
---
# Source: chart/templates/deployment.yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
${1:+  namespace: $1}
spec: {}
---
apiVersion: v1
kind: Service
metadata:
  name: web
EOF
}

@test "release_objects: an object found by both paths appears once" {
  live Deployment default web '{"app.kubernetes.io/instance":"rel"}'
  selector_returns "$LIVE_DIR/Deployment.default.web.json"
  dep_manifest
  call default Deployment
  [ $status -eq 0 ]
  [ "$(names)" = "Deployment/default/web" ]
}

@test "release_objects: the selector finds nothing, the manifest Deployment is found" {
  live Deployment default web
  dep_manifest
  call default Deployment
  [ $status -eq 0 ]
  [ "$(names)" = "Deployment/default/web" ]
  [ "$(jq -r '.kind' "$TEST_TMPDIR/out")" = "List" ]
}

@test "release_objects: a labelled object and an unlabelled manifest object are both returned" {
  live ConfigMap default cm '{"app.kubernetes.io/instance":"rel"}'
  live Deployment default web
  selector_returns "$LIVE_DIR/ConfigMap.default.cm.json"
  dep_manifest
  call default Deployment,ConfigMap
  [ $status -eq 0 ]
  [ "$(names)" = "ConfigMap/default/cm Deployment/default/web" ]
}

@test "release_objects: only the asked kinds are read from the manifest (case does not matter)" {
  live Deployment default web
  live Service default web
  dep_manifest
  call default deployment
  [ $status -eq 0 ]
  [ "$(names)" = "Deployment/default/web" ]
  run grep -c '"kind":"Service"' "$STDIN_LOG"
  [ "$output" -eq 0 ]
}

@test "release_objects: kinds=rolebinding does not read a Role from the manifest" {
  live Role default r
  live RoleBinding default rb
  printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: Role\nmetadata:\n  name: r\n---\napiVersion: rbac.authorization.k8s.io/v1\nkind: RoleBinding\nmetadata:\n  name: rb\n' > "$MANIFEST"
  call default rolebinding
  [ $status -eq 0 ]
  [ "$(names)" = "RoleBinding/default/rb" ]
}

@test "release_objects: kinds=serviceaccount does not read a Service from the manifest" {
  live Service default web
  live ServiceAccount default web
  printf 'apiVersion: v1\nkind: Service\nmetadata:\n  name: web\n---\napiVersion: v1\nkind: ServiceAccount\nmetadata:\n  name: web\n' > "$MANIFEST"
  call default serviceaccount
  [ $status -eq 0 ]
  [ "$(names)" = "ServiceAccount/default/web" ]
}

@test "release_objects: two Gateway objects of two API groups with one name both stay" {
  jq -nc '{apiVersion: "networking.istio.io/v1", kind: "Gateway", metadata: {name: "gw", namespace: "default"}}' > "$TEST_TMPDIR/istio.json"
  jq -nc '{apiVersion: "gateway.networking.k8s.io/v1", kind: "Gateway", metadata: {name: "gw", namespace: "default"}}' > "$LIVE_DIR/Gateway.default.gw.json"
  selector_returns "$TEST_TMPDIR/istio.json"
  printf 'apiVersion: gateway.networking.k8s.io/v1\nkind: Gateway\nmetadata:\n  name: gw\n' > "$MANIFEST"
  call default Gateway
  [ $status -eq 0 ]
  [ "$(jq -r '[.items[].apiVersion] | sort | join(" ")' "$TEST_TMPDIR/out")" = "gateway.networking.k8s.io/v1 networking.istio.io/v1" ]
}

@test "release_objects: a manifest object with metadata.namespace=other is read in other" {
  live Deployment other web
  dep_manifest other
  call default Deployment
  [ $status -eq 0 ]
  [ "$(names)" = "Deployment/other/web" ]
  run grep -c '"namespace":"other"' "$STDIN_LOG"
  [ "$output" -eq 1 ]
  ! grep -q -- ' -n ' <(grep -- ' -f ' "$KUBECTL_LOG")
}

@test "release_objects: a manifest object without a namespace is read in <namespace>" {
  live Deployment ns1 web
  dep_manifest
  call ns1 Deployment
  [ $status -eq 0 ]
  [ "$(names)" = "Deployment/ns1/web" ]
  grep -q '"namespace":"ns1"' "$STDIN_LOG"
}

@test "release_objects: a manifest object that is NotFound live is left out" {
  dep_manifest
  call default Deployment
  [ $status -eq 0 ]
  [ "$(jq -c '.' "$TEST_TMPDIR/out")" = '{"apiVersion":"v1","kind":"List","items":[]}' ]
}

@test "release_objects: no manifest object of the asked kinds gives an empty List and no file query" {
  dep_manifest
  call default secret
  [ $status -eq 0 ]
  [ "$(jq -c '.items' "$TEST_TMPDIR/out")" = '[]' ]
  run grep -c -- ' -f ' "$KUBECTL_LOG"
  [ "$output" -eq 0 ]
}

@test "release_objects: helm failure returns 1, names helm, prints no List" {
  HELM_FAIL=1 call default Deployment
  [ $status -eq 1 ]
  grep -q 'helm get manifest rel -n default failed' "$TEST_TMPDIR/err"
  [ ! -s "$TEST_TMPDIR/out" ]
}

@test "release_objects: a failed selector query returns 1 and prints no List" {
  live Deployment default web
  dep_manifest
  KUBECTL_FAIL_SEL=1 call default Deployment
  [ $status -eq 1 ]
  grep -q 'selector query refused' "$TEST_TMPDIR/err"
  [ ! -s "$TEST_TMPDIR/out" ]
}

@test "release_objects: a failed manifest object query returns 1 and prints no List" {
  live ConfigMap default cm '{"app.kubernetes.io/instance":"rel"}'
  selector_returns "$LIVE_DIR/ConfigMap.default.cm.json"
  dep_manifest
  KUBECTL_FAIL_FILE=1 call default Deployment,ConfigMap
  [ $status -eq 1 ]
  grep -q 'file query refused' "$TEST_TMPDIR/err"
  [ ! -s "$TEST_TMPDIR/out" ]
}

@test "release_objects: the yaml argument prints a YAML List" {
  live Deployment default web
  dep_manifest
  call default Deployment yaml
  [ $status -eq 0 ]
  [ "$(yq '.kind' "$TEST_TMPDIR/out")" = "List" ]
  [ "$(yq '.items[0].metadata.name' "$TEST_TMPDIR/out")" = "web" ]
  ! head -c1 "$TEST_TMPDIR/out" | grep -q '{'
}

@test "release_objects: KUBE_CONTEXT reaches kubectl and helm" {
  live Deployment default web
  dep_manifest
  KUBE_CONTEXT=kind-x call default Deployment
  [ $status -eq 0 ]
  [ "$(grep -c -- '^--context kind-x ' "$KUBECTL_LOG")" -eq 2 ]
  grep -q -- '^--kube-context kind-x get manifest rel -n default' "$HELM_LOG"
}

@test "release_objects: RELEASE unset returns 1 and calls nothing" {
  unset RELEASE
  call default Deployment
  [ $status -eq 1 ]
  grep -q 'RELEASE is not set' "$TEST_TMPDIR/err"
  [ ! -s "$KUBECTL_LOG" ] && [ ! -s "$HELM_LOG" ]
}

@test "release_manifest: prints the manifest; helm failure returns 1" {
  dep_manifest
  run bash -c "source '$HELPERS_LIB'; release_manifest default"
  [ $status -eq 0 ]
  [[ "$output" == *"kind: Deployment"* ]]
  HELM_FAIL=1 run bash -c "source '$HELPERS_LIB'; release_manifest default"
  [ $status -eq 1 ]
  [[ "$output" == *"helm get manifest rel -n default failed"* ]]
}
