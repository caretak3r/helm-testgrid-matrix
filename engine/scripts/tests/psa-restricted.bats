#!/usr/bin/env bats
# Exercise both product install paths. Only local Helm renders use the real CLI.

setup() {
  set -o pipefail
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PROJECT_DIR="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT_DIR" ] || PROJECT_DIR="$ENGINE/../../../../examples/sample-product-chart"
  export PROJECT_DIR KUBE_CONTEXT=kind-test NAMESPACE=sample-restricted RELEASE=ledger-api
  export CALLS="$BATS_TEST_TMPDIR/calls" PODS="$BATS_TEST_TMPDIR/pods.json"
  export REPORTS_DIR="$BATS_TEST_TMPDIR/reports" HELM_REPOSITORY_CONFIG="$BATS_TEST_TMPDIR/repos.yaml"
  export REAL_HELM="$(command -v helm)"
  local scripts="$BATS_TEST_TMPDIR/scripts" bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$scripts" "$bin"
  export PATH="$bin:$PATH"
  SCENARIO="$PROJECT_DIR/chart-test/scenarios/security/security-psa-restricted.yaml"
  PROBE="$PROJECT_DIR/chart-test/assertions/psa-restricted.sh"
  RUNNER="$scripts/run-scenario.sh"
  APPLY="$scripts/apply-scenario.sh"
  cp -f "$ENGINE/scripts/"{run,apply}-scenario.sh "$scripts/"
  ln -s "$ENGINE/scripts/lib" "$scripts/lib"
  ln -s "$ENGINE/asserts" "$BATS_TEST_TMPDIR/asserts"
  ln -s "$ENGINE/templates" "$BATS_TEST_TMPDIR/templates"
  for name in cluster-up cluster-down; do
    printf 'echo "%s" >> "%s"\n' "$name" "$CALLS" > "$scripts/$name.sh"
  done
  for name in kind minikube docker; do
    printf '#!/bin/sh\nexit 1\n' > "$bin/$name"
  done
  cat > "$bin/helm" <<'EOF'
#!/bin/sh
echo "helm $*" >> "$CALLS"
case "$1" in
  template|show) exec "$REAL_HELM" "$@" ;;
  --kube-context) [ "$2 $3" = "kind-test upgrade" ] ;;
  version) echo v3 ;;
  *) exit 1 ;;
esac
EOF
  cat > "$bin/kubectl" <<'EOF'
#!/usr/bin/env bash
set -eu
echo "kubectl $*" >> "$CALLS"
case "$*" in
  config*|version*) exit 0 ;;
esac
[ "$1 $2" = "--context kind-test" ] || exit 90
shift 2
case "$*" in
  "get ns $NAMESPACE") [ "${EXISTS:-0}" = 1 ] ;;
  "create ns $NAMESPACE") exit 0 ;;
  "label namespace $NAMESPACE "*) exit "${LABEL_RC:-0}" ;;
  "get namespace $NAMESPACE -o json")
    if [ "${LEVEL:-}" = absent ]; then echo '{"metadata":{}}'; exit 0; fi
    printf '{"metadata":{"labels":{"pod-security.kubernetes.io/enforce":"%s"}}}\n' "${LEVEL:-restricted}" ;;
  "-n $NAMESPACE run psa-"*" --dry-run=server")
    [ "${DENIAL:-}" != allowed ] || exit 0
    echo "Error from server (Forbidden): violates PodSecurity \"${DENIAL:-restricted}:latest\"" >&2
    exit 1 ;;
  "get pods -n $NAMESPACE -l app.kubernetes.io/instance=$RELEASE -o name") echo pod/ledger-api-1 ;;
  "get pods -n $NAMESPACE -l app.kubernetes.io/instance=$RELEASE -o jsonpath="*) echo True ;;
  "get pods -n $NAMESPACE -l app.kubernetes.io/instance=$RELEASE --no-headers") echo ledger-api-1 ;;
  "-n $NAMESPACE get pods -l app.kubernetes.io/instance=$RELEASE -o json") cat "$PODS" ;;
  "-n $NAMESPACE exec -i ledger-api-1 -c ledger-api -- sh -es -- $RELEASE.$NAMESPACE.svc "*)
    # Execute the actual in-container probe against a disposable document root.
    cd "$BATS_TEST_TMPDIR"
    if [ "${NO_VOLUME:-0}" = 0 ]; then mkdir -p www; fi
    echo "overlay / overlay ${ROOT_MODE:-ro},relatime 0 0" > mounts
    sed 's|/proc/mounts|mounts|g; s|/www/|www/|g' | sh -es -- "${@: -2}" ;;
  *) exit 1 ;;
esac
EOF
  cat > "$bin/wget" <<'EOF'
#!/bin/sh
[ "$1 $2 $3" = "-T 10 -qO-" ] || exit 1
case "$4" in "http://$RELEASE.$NAMESPACE.svc/psa-"*) ;; *) exit 1 ;; esac
case "${HTTP:-ok}" in
  ok) cat "www/${4##*/}" ;;
  stale) echo stale ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$bin/"*
  INPUT="$BATS_TEST_TMPDIR/input.yaml"
  cat > "$INPUT" <<'EOF'
id: test-labels
cluster: {provider: kind}
product:
  chart: integration-charts/external-secrets
  release: ledger-api
  namespace: sample-restricted
  namespace_labels:
    pod-security.kubernetes.io/enforce: restricted
    example.org/Team_1: "123"
    empty: ""
asserts:
  - type: pods-ready
    namespace: sample-restricted
    selector: app.kubernetes.io/instance=ledger-api
EOF
}

render_pod() {
  helm template "$RELEASE" "$PROJECT_DIR/$(yq '.product.chart' "$SCENARIO")" -n "$NAMESPACE" |
    yq -o=json 'select(.kind == "Deployment") | .spec.template' |
    jq -s 'map(.metadata.name = "ledger-api-1" |
      .status = {phase:"Running",conditions:[{type:"Ready",status:"True"}]}) | {items:.}' > "$PODS"
}

@test "namespace labels: schema accepts qualified keys and rejects invalid keys, values and shapes" {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema unavailable"
  local schema="$ENGINE/templates/scenario.schema.json" bad="$BATS_TEST_TMPDIR/bad.yaml" labels
  check-jsonschema --schemafile "$schema" "$INPUT" "$SCENARIO"
  for labels in 'null' '[]' '{"x":false}' '{"--all":"x"}' '{"bad./name":"x"}' '{"x":"bad value"}'; do
    yq ".product.namespace_labels = $labels" "$INPUT" > "$bad"
    run check-jsonschema --schemafile "$schema" "$bad"
    [ "$status" -ne 0 ]
    [[ "$output" == *namespace_labels* ]]
  done
}

@test "namespace labels: runner creates and labels before Helm, replay labels an existing namespace once" {
  run bash "$RUNNER" "$INPUT"
  [ "$status" -eq 0 ]
  local label="kubectl --context kind-test label namespace $NAMESPACE pod-security.kubernetes.io/enforce=restricted example.org/Team_1=123 empty="
  local install="helm --kube-context kind-test upgrade --install ledger-api"
  local create="kubectl --context kind-test create ns $NAMESPACE"
  local args="--namespace $NAMESPACE --wait --timeout 5m"
  [ "$(grep -E ' create ns | label namespace | upgrade ' "$CALLS")" = "$(printf '%s\n' \
    "$create" "$label" "$install $PROJECT_DIR/integration-charts/external-secrets $args")" ]
  local bundle
  bundle=$(find "$REPORTS_DIR" -name artifacts -type d)
  : > "$CALLS"
  run env PROJECT_DIR="$bundle" EXISTS=1 bash "$APPLY" "$bundle/scenario.yaml"
  [ "$status" -eq 0 ]
  [ "$(grep -E ' create ns | label namespace | upgrade ' "$CALLS")" = "$label"$'\n'"$install $bundle/./chart $args" ]
}

@test "namespace labels: no product changes during preinstall, no labels for legacy scenarios" {
  run bash "$APPLY" --preinstall-only "$INPUT"
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  yq -i 'del(.product.namespace_labels)' "$INPUT"
  bash "$APPLY" "$INPUT"
  grep -F -- "--namespace $NAMESPACE --create-namespace --wait" "$CALLS"
  run grep -q ' label namespace ' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "namespace labels: invalid direct runs fail before cluster access or preinstall" {
  local script bad="$BATS_TEST_TMPDIR/bad.yaml" expr
  for expr in '.namespace_labels = false' '.namespace_labels = {"x":1}' '.namespace_labels = {"--all":"x"}' \
              '.namespace_labels = {"x":"a\nother=b"}' '.namespace = "--all"'; do
    yq ".product$expr" "$INPUT" > "$bad"
    for script in "$RUNNER" "$APPLY"; do
      run bash "$script" "$bad"
      [ "$status" -ne 0 ]
      [[ "$output" == *"product.namespace"* ]]
      [ ! -s "$CALLS" ]
    done
  done
}

@test "namespace labels: label conflicts abort both installs and leave a failed runner result" {
  export LABEL_RC=1
  run bash "$RUNNER" "$INPUT"
  [ "$status" -eq 1 ]
  yq -e '.status == "FAIL" and .fail_stage == "product-install" and (.fail_msg | contains("namespace"))' "$REPORTS_DIR"/*/result.yaml
  run bash "$APPLY" "$INPUT"
  [ "$status" -ne 0 ]
  [ "$(grep -c ' label namespace ' "$CALLS")" -eq 2 ]
  run grep -q ' upgrade ' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "Restricted: live kind scenario renders the security settings and exercises the full stubbed runner" {
  yq -o=json "$SCENARIO" | jq -e '
    .tier == "live" and .cluster.provider == "kind" and .category == "security" and
    .product.namespace_labels["pod-security.kubernetes.io/enforce"] == "restricted" and
    [.asserts[].type] == ["security-context","pods-ready","smoke-script"]'
  render_pod
  run bash "$RUNNER" "$SCENARIO"
  cat "$REPORTS_DIR"/*/result.yaml
  [ "$status" -eq 0 ]
  grep -Fx "kubectl --context kind-test label namespace $NAMESPACE pod-security.kubernetes.io/enforce=restricted" "$CALLS"
  yq -o=json "$REPORTS_DIR"/*/result.yaml | jq -e '
    .status == "PASS" and [.asserts[].depth_level] == ["L0","L2","L3"] and all(.asserts[]; .status == "PASS")'
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/www")" ]
}

@test "Restricted: a label alone, an unrelated denial or an absent label cannot prove enforcement" {
  render_pod
  for override in LEVEL=absent LEVEL=baseline DENIAL=allowed DENIAL=baseline; do
    run env "$override" "$PROBE"
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL:"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
  done
  run grep -q ' exec ' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "Restricted: no pods, unready pods, insecure live settings and non-emptyDir storage fail" {
  local change
  render_pod
  cp -f "$PODS" "$PODS.base"
  for change in '.items=[]' '.items+=.items' '.items[0].status.conditions=[]' '.items[0].spec.securityContext.runAsNonRoot=false' \
    '.items[0].spec.securityContext.seccompProfile.type="Unconfined"' 'del(.items[0].spec.volumes[0].emptyDir)' \
    '.items[0].spec.containers[0].volumeMounts[0].readOnly=true' \
    '.items[0].spec.containers[0].securityContext.runAsNonRoot=false' \
    '.items[0].spec.containers[0].securityContext.seccompProfile.type="Localhost"' \
    '.items[0].spec.containers[0].securityContext.readOnlyRootFilesystem=false' \
    '.items[0].spec.containers[0].securityContext.allowPrivilegeEscalation=true' \
    '.items[0].spec.containers[0].securityContext.capabilities.drop=[]'; do
    jq "$change" "$PODS.base" > "$PODS"
    run "$PROBE"
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL:"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
  done
  run grep -q ' exec ' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "Restricted: missing volume, writable root, failed HTTP and stale bodies fail without leaving a probe file" {
  render_pod
  run env NO_VOLUME=1 "$PROBE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cannot create an emptyDir file"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
  for override in ROOT_MODE=rw HTTP=error HTTP=stale; do
    run env "$override" "$PROBE"
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL:"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
    case "$override" in
      ROOT_MODE=rw) [[ "$output" == *"Root mount is not read-only"* ]] ;;
      HTTP=error) [[ "$output" == *"HTTP GET failed"* ]] ;;
      HTTP=stale) [[ "$output" == *"did not return the new file"* ]] ;;
    esac
    [ -d "$BATS_TEST_TMPDIR/www" ]
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/www")" ]
  done
}
