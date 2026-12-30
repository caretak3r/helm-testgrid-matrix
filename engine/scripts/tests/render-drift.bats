#!/usr/bin/env bats
# Use the real runner with a recorded Helm render and a stub API response.

setup() {
  bats_require_minimum_version 1.5.0
  local bin="$BATS_TEST_TMPDIR/bin" scripts="$BATS_TEST_TMPDIR/scripts" tool
  export PROJECT_DIR="$BATS_TEST_TMPDIR/product" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export PATH="$bin:$PATH" CALLS="$BATS_TEST_TMPDIR/calls" KUBE_CONTEXT=kind-drift
  export RENDER="$BATS_TEST_TMPDIR/render" LIVE="$BATS_TEST_TMPDIR/live"
  RUNNER="$scripts/run-scenario.sh"
  SCENARIO="$PROJECT_DIR/scenario.yaml"
  mkdir -p "$bin" "$scripts" "$PROJECT_DIR/chart" "$PROJECT_DIR/chart-test/asserts"
  cp -f "$BATS_TEST_DIRNAME/../run-scenario.sh" "$RUNNER"
  ln -s "$BATS_TEST_DIRNAME/../lib" "$scripts/lib"
  ln -s "$BATS_TEST_DIRNAME/../../asserts" "$BATS_TEST_TMPDIR/asserts"
  for tool in cluster-up cluster-down apply-scenario; do
    echo 'exit 0' > "$scripts/$tool.sh"
  done
  for tool in kind docker minikube; do
    printf '#!/bin/sh\nexit 0\n' > "$bin/$tool"
  done
  cat > "$bin/helm" <<'EOF'
#!/bin/sh
case "$1" in
  template)
    echo "template $*" >> "$CALLS"
    cat "$RENDER"
    exit "${RENDER_RC:-0}" ;;
  --kube-context)
    if [ "$3" = upgrade ]; then
      echo "install $*" >> "$CALLS"
      exit "${INSTALL_RC:-0}"
    fi ;;
  show) echo '{}' ;;
esac
EOF
  cat > "$bin/kubectl" <<'EOF'
#!/bin/sh
case "$*" in
  *"get -f -"* )
    echo "read $*" >> "$CALLS"
    # A child that outlives its parent, like a kubectl credential plugin. When
    # that child dies, kubectl still hangs: only a kill of kubectl itself ends it.
    [ -z "$READ_SLEEP" ] || { sleep "$READ_SLEEP" & echo "$$ $!" > "$CALLS.pids"; wait; exec sleep "$READ_SLEEP"; }
    cat > "$CALLS.stdin"
    cat "$LIVE"
    [ -z "$READ_ERR" ] || echo "$READ_ERR" >&2
    exit "${READ_RC:-0}" ;;
esac
EOF
  printf 'echo assert >> "%s"\n' "$CALLS" > "$PROJECT_DIR/chart-test/asserts/probe.sh"
  chmod +x "$bin/"* "$PROJECT_DIR/chart-test/asserts/probe.sh"
  echo 'replicas: 1' > "$PROJECT_DIR/base values.yaml"
  cat > "$SCENARIO" <<'EOF'
id: drift
cluster: {provider: kind, k8s_version: v1.31.1}
product: {chart: chart, release: demo, namespace: shop, values: base values.yaml, set: {replicas: 2}}
asserts: [{type: probe}]
EOF
  cat > "$RENDER" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec: {replicas: 2}
EOF
  echo '{"kind":"Deployment","apiVersion":"apps/v1","metadata":{"name":"web","namespace":"shop"},"spec":{"replicas":2}}' > "$LIVE"
}

run_drift() {
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 0 ]
  local report
  report=$(find "$REPORTS_DIR" -type d -name artifacts)
  DRIFT="$report/render-drift.yaml"
  [ -s "$DRIFT" ]
  [ "$(yq .status "$report/../result.yaml")" = PASS ]
}

@test "drift reuses the schema render and reads live identities after install before asserts" {
  echo '{}' > "$PROJECT_DIR/chart/values.schema.json"
  cat > "$LIVE" <<'EOF'
{"kind":"Deployment","apiVersion":"apps/v1","spec":{"replicas":2},"status":{"readyReplicas":1},
 "metadata":{"namespace":"shop","name":"web","uid":"u","resourceVersion":"42","generation":1,
   "creationTimestamp":"now","managedFields":[{}],"labels":{"app.kubernetes.io/managed-by":"Helm"},
   "annotations":{"meta.helm.sh/release-name":"demo","meta.helm.sh/release-namespace":"shop",
                  "deployment.kubernetes.io/revision":"1"}}}
EOF
  run_drift
  [ "$(cut -d' ' -f1 "$CALLS")" = $'template\ninstall\nread\nassert' ]
  grep -Fx "template template demo $PROJECT_DIR/chart --namespace shop --kube-version v1.31.1 -f $PROJECT_DIR/base values.yaml --set-json replicas=2" "$CALLS"
  grep -E '^read --context kind-drift get -f - .*--ignore-not-found' "$CALLS"
  jq -e '. == {apiVersion:"apps/v1",kind:"Deployment",metadata:{name:"web",namespace:"shop"}}' "$CALLS.stdin"
  yq -o=json '.' "$DRIFT" | jq -e '.status == "match" and .rendered == 1 and .differences == []'
}

@test "drift matches unordered objects by identity, reports adds, changes, removals and missing resources" {
  cat >> "$RENDER" <<'EOF'
---
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: other}
spec: {replicas: 1}
---
apiVersion: v1
kind: Service
metadata: {name: web}
---
apiVersion: v1
kind: Pod
metadata: {generateName: test-, annotations: {helm.sh/hook: test}}
EOF
  cat > "$LIVE" <<'EOF'
{"apiVersion":"v1","kind":"List","items":[
  {"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"web","namespace":"other"},"spec":{"replicas":1}},
  {"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"web","namespace":"shop","annotations":{"example.org/inject":"yes"}},"spec":{"replicas":3,"strategy":{}}}
]}
EOF
  yq -i 'select(di == 0).spec.paused = false' "$RENDER"
  run_drift
  jq -se 'length == 3 and .[1].metadata.namespace == "other" and .[2].kind == "Service"' "$CALLS.stdin"
  yq -o=json '.' "$DRIFT" | jq -e '
    .status == "drift" and .rendered == 3 and (.differences | length == 2) and
    (.differences[0] | .kind == "Deployment" and .name == "web" and .namespace == "shop" and
      .changes == [{op:"add",path:"/metadata/annotations"}, {op:"remove",path:"/spec/paused"},
                   {op:"replace",path:"/spec/replicas"}, {op:"add",path:"/spec/strategy"}]) and
    (.differences[1] | .kind == "Service" and .name == "web" and .missing == true)'
}

@test "drift omits payloads, last-applied configuration and values from pod mutations" {
  cat > "$RENDER" <<'EOF'
apiVersion: v1
kind: List
items:
  - apiVersion: v1
    kind: Secret
    metadata: {name: demo}
    stringData: {password: synthetic-input}
  - apiVersion: v1
    kind: Pod
    metadata: {name: web}
    spec: {containers: [{env: [{name: TOKEN, value: synthetic-old}]}]}
EOF
  cat > "$LIVE" <<'EOF'
{"kind":"List","items":[
  {"apiVersion":"v1","kind":"Secret","metadata":{"name":"demo","namespace":"shop","annotations":{"kubectl.kubernetes.io/last-applied-configuration":"synthetic-copy"}},"data":{"password":"synthetic-data"}},
  {"apiVersion":"v1","kind":"Pod","metadata":{"name":"web","namespace":"shop"},"spec":{"containers":[{"env":[{"name":"TOKEN","value":"synthetic-new"}]}]}}
]}
EOF
  run_drift
  [[ "$output" != *synthetic-* ]]
  run grep -E 'synthetic-|password|last-applied' "$DRIFT" "$CALLS.stdin"
  [ "$status" -eq 1 ]
  yq -o=json '.' "$DRIFT" | jq -e '.rendered == 2 and (.differences | length == 1) and
    .differences[0].changes == [{op:"replace",path:"/spec/containers/0/env/0/value"}]'
}

@test "a successful empty read means missing, not a match" {
  : > "$LIVE"
  run_drift
  yq -e '.status == "drift" and .differences[0].missing == true' "$DRIFT"
}

@test "cluster resources and slash-containing keys use live scope and JSON Pointer escaping" {
  cat > "$RENDER" <<'EOF'
apiVersion: v1
kind: Namespace
metadata: {name: shop, labels: {example.org/env: dev}}
EOF
  echo '{"kind":"Namespace","apiVersion":"v1","metadata":{"name":"shop","labels":{"example.org/env":"qa"}}}' > "$LIVE"
  run_drift
  yq -o=json '.' "$DRIFT" | jq -e '.differences[0] |
    .namespace == null and .changes == [{op:"replace",path:"/metadata/labels/example.org~1env"}]'
}

@test "an API failure discards partial output and keeps the scenario verdict" {
  export READ_RC=1
  run_drift
  yq -e '.status == "unavailable" and .reason == "live-read-failed"' "$DRIFT"
}

@test "a live read over the time limit stops, reports a time-limit reason and keeps the scenario verdict" {
  export READ_SLEEP=30 CTS_RENDER_DRIFT_TIMEOUT=1
  local start=$SECONDS
  run_drift
  [ $((SECONDS - start)) -lt 15 ]
  [ "$(yq -o=json -I0 '.' "$DRIFT")" = '{"status":"unavailable","reason":"live-read-timeout"}' ]
  grep -q -- '--request-timeout=1s' "$CALLS"
}

@test "a live read over the time limit leaves no kubectl or background job running" {
  export READ_SLEEP=30 CTS_RENDER_DRIFT_TIMEOUT=1
  run_drift
  local pid i alive
  for i in $(seq 20); do
    alive=
    for pid in $(cat "$CALLS.pids"); do ! kill -0 "$pid" 2>/dev/null || alive=1; done
    [ -n "$alive" ] || break
    sleep 0.1
  done
  [ -z "$alive" ]
}

# The runner hides the helper's stderr, so call the helper directly, as the
# runner does: with pipefail and as a pipeline stage. kubectl_ctx runs a
# command after kubectl. So kubectl stays a child process on every bash, and
# bash 3.2 (macOS /bin/bash) prints "Terminated" for it. The script prints the
# INT trap that is left after the call.
write_direct_script() {
  cat > "$BATS_TEST_TMPDIR/direct.sh" <<EOF
set -o pipefail
. "$BATS_TEST_DIRNAME/../lib/render-drift.sh"
kubectl_ctx() { local rc; kubectl --context x "\$@"; rc=\$?; return \$rc; }
echo '{}' | { _drift_live_read "\$1"; rc=\$?; trap -p INT; exit \$rc; }
EOF
}

# $3 is a directory to put first in PATH.
live_read_stderr() {
  write_direct_script
  PATH="${3:+$3:}$PATH" run --separate-stderr "$1" "$BATS_TEST_TMPDIR/direct.sh" "$2"
}

# The job that a deadline kills is the shell around kubectl, and its message goes
# to stderr only if the shell reports it before the kill arrives. A pkill that
# returns late makes that race certain.
slow_pkill_dir() {
  mkdir "$BATS_TEST_TMPDIR/slow"
  printf '#!/bin/sh\n%s "$@"; rc=$?; sleep 0.5; exit $rc\n' "$(command -v pkill)" > "$BATS_TEST_TMPDIR/slow/pkill"
  chmod +x "$BATS_TEST_TMPDIR/slow/pkill"
  echo "$BATS_TEST_TMPDIR/slow"
}

@test "a live read killed at the deadline prints no job message on stderr" {
  export READ_SLEEP=30
  local sh dir slow
  slow=$(slow_pkill_dir)
  for sh in /bin/bash "$BASH"; do
    for dir in "" "$slow"; do
      live_read_stderr "$sh" 1 "$dir"
      [ "$status" -eq 124 ]
      [ -z "$stderr" ]
    done
  done
}

@test "a live read leaves no INT trap behind, after success and after the deadline" {
  local sh
  for sh in /bin/bash "$BASH"; do
    live_read_stderr "$sh" 5
    [ "$status" -eq 0 ]
    [[ $output != *trap* ]]
    READ_SLEEP=30 live_read_stderr "$sh" 1
    [ "$status" -eq 124 ]
    [[ $output != *trap* ]]
  done
}

@test "an interrupted live read removes its kubectl output and error files" {
  export READ_SLEEP=30
  local made="$BATS_TEST_TMPDIR/made" stub="$BATS_TEST_TMPDIR/mktemp-dir"
  mkdir "$made" "$stub"
  # BSD mktemp ignores TMPDIR, so name the directory in a template.
  printf '#!/bin/sh\nexec %s "%s/tmp.XXXXXX"\n' "$(command -v mktemp)" "$made" > "$stub/mktemp"
  chmod +x "$stub/mktemp"
  write_direct_script
  # Own process group, so one signal reaches the helper as Ctrl-C does.
  PATH="$stub:$PATH" perl -e 'setpgrp(0, 0); $SIG{INT} = "DEFAULT"; exec @ARGV' bash "$BATS_TEST_TMPDIR/direct.sh" 30 > /dev/null 2>&1 3>&- &
  local pid=$! i
  for i in $(seq 50); do [ -s "$CALLS.pids" ] && break; sleep 0.1; done
  [ -s "$CALLS.pids" ]
  [ "$(ls "$made" | wc -l)" -eq 2 ]
  kill -INT -- "-$pid"
  wait "$pid" || true
  kill $(cat "$CALLS.pids") 2> /dev/null || true
  [ -z "$(ls -A "$made")" ]
}

@test "a live read that kubectl fails keeps the kubectl error on stderr" {
  export READ_RC=3 READ_ERR="kubectl boom"
  local sh
  for sh in /bin/bash "$BASH"; do
    live_read_stderr "$sh" 5
    [ "$status" -eq 3 ]
    [ "$stderr" = "kubectl boom" ]
  done
}

@test "a bad time limit falls back to the 120 second default" {
  local value
  for value in 0 abc -3 1.5 ''; do
    export CTS_RENDER_DRIFT_TIMEOUT="$value"
    rm -rf "$REPORTS_DIR" "$CALLS"
    run_drift
    yq -e '.status == "match"' "$DRIFT"
    grep -q -- '--request-timeout=10s' "$CALLS"
  done
}

@test "malformed live data cannot become a clean comparison" {
  echo '{"kind":"List","items":[{}]}' > "$LIVE"
  run_drift
  yq -e '.status == "unavailable" and .reason == "invalid-live-data"' "$DRIFT"
}

@test "duplicate live identities cannot mask a changed object" {
  jq '{kind:"List",items:[(.spec.replicas = 3), .]}' "$LIVE" > "$LIVE.list"
  mv -f "$LIVE.list" "$LIVE"
  run_drift
  yq -e '.status == "unavailable" and .reason == "invalid-live-data"' "$DRIFT"
}

@test "duplicate rendered identities after namespace defaulting prevent a live read" {
  cat >> "$RENDER" <<'EOF'
---
apiVersion: apps/v1
kind: Deployment
metadata: {namespace: shop, name: web}
spec: {replicas: 2}
EOF
  run_drift
  yq -e '.status == "unavailable" and .reason == "invalid-render"' "$DRIFT"
  [ ! -e "$CALLS.stdin" ]
}

@test "a failed render discards partial output and defers to install" {
  export RENDER_RC=1
  run_drift
  yq -e '.status == "unavailable" and .reason == "render-failed"' "$DRIFT"
  [ ! -e "$CALLS.stdin" ]
}

@test "an invalid document after a valid one prevents partial comparisons" {
  printf '%s\n' '---' 'kind: [synthetic-invalid' >> "$RENDER"
  run_drift
  yq -e '.status == "unavailable" and .reason == "invalid-render"' "$DRIFT"
  [[ "$output" != *synthetic-invalid* ]]
  [ ! -e "$CALLS.stdin" ]
}

@test "no rendered objects means no live read and no claim of a match" {
  echo '---' > "$RENDER"
  run_drift
  yq -e '.status == "unavailable" and .reason == "no-resources"' "$DRIFT"
  [ ! -e "$CALLS.stdin" ]
}

@test "an install failure never probes for drift" {
  export INSTALL_RC=1
  run bash "$RUNNER" "$SCENARIO"
  [ "$status" -eq 1 ]
  [ "$(cut -d' ' -f1 "$CALLS")" = $'template\ninstall' ]
  [ "$(yq '.fail_stage' "$REPORTS_DIR"/*/result.yaml)" = product-install ]
  [ ! -e "$CALLS.stdin" ]
}

@test "null, empty and absent label and annotation maps all match, also in a pod template" {
  cat > "$RENDER" <<'EOF2'
apiVersion: v1
kind: List
items:
  - apiVersion: v1
    kind: Service
    metadata: {name: web, annotations: null, labels: null}
  - apiVersion: v1
    kind: ConfigMap
    metadata: {name: empty, annotations: {}, labels: {}}
  - apiVersion: apps/v1
    kind: Deployment
    metadata: {name: web, annotations: null}
    spec: {replicas: 2, template: {metadata: {annotations: null, labels: null}}}
EOF2
  cat > "$LIVE" <<'EOF2'
{"kind":"List","items":[
  {"apiVersion":"v1","kind":"Service","metadata":{"name":"web","namespace":"shop"}},
  {"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"empty","namespace":"shop"}},
  {"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"web","namespace":"shop"},"spec":{"replicas":2,"template":{"metadata":{}}}}
]}
EOF2
  run_drift
  yq -o=json '.' "$DRIFT" | jq -e '.status == "match" and .rendered == 3 and .differences == []'
}

@test "a changed or live-only annotation still drifts when the render has a map" {
  cat > "$RENDER" <<'EOF2'
apiVersion: v1
kind: Service
metadata: {name: web, annotations: {example.org/a: one, example.org/b: one}}
EOF2
  cat > "$LIVE" <<'EOF2'
{"kind":"Service","apiVersion":"v1","metadata":{"name":"web","namespace":"shop",
  "annotations":{"example.org/a":"one","example.org/b":"two","example.org/c":"one"}}}
EOF2
  run_drift
  yq -o=json '.' "$DRIFT" | jq -e '.status == "drift" and (.differences[0].changes ==
    [{op:"replace",path:"/metadata/annotations/example.org~1b"}, {op:"add",path:"/metadata/annotations/example.org~1c"}])'
  run grep -E 'one|two' "$DRIFT"
  [ "$status" -eq 1 ]
}

@test "a scalar or array spec.template in a custom resource does not make the comparison fail" {
  cat > "$RENDER" <<'EOF2'
apiVersion: v1
kind: List
items:
  - apiVersion: example.org/v1
    kind: Widget
    metadata: {name: scalar}
    spec: {template: t}
  - apiVersion: example.org/v1
    kind: Widget
    metadata: {name: array}
    spec: {template: [a, b]}
  - apiVersion: example.org/v1
    kind: Widget
    metadata: {name: plain}
    spec: scalar-spec
EOF2
  cat > "$LIVE" <<'EOF2'
{"kind":"List","items":[
  {"apiVersion":"example.org/v1","kind":"Widget","metadata":{"name":"scalar","namespace":"shop"},"spec":{"template":"t"}},
  {"apiVersion":"example.org/v1","kind":"Widget","metadata":{"name":"array","namespace":"shop"},"spec":{"template":["a","b"]}},
  {"apiVersion":"example.org/v1","kind":"Widget","metadata":{"name":"plain","namespace":"shop"},"spec":"scalar-spec"}
]}
EOF2
  run_drift
  yq -o=json '.' "$DRIFT" | jq -e '.status == "match" and .rendered == 3 and .differences == []'
}
