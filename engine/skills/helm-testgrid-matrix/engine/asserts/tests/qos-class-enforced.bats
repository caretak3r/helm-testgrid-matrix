#!/usr/bin/env bats
# Use real Helm templates. Only the cluster and admission responses are stubbed.
setup() {
  set -o pipefail
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PROJECT_DIR="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT_DIR" ] || PROJECT_DIR="$ENGINE/../../../../examples/sample-product-chart"
  export PROJECT_DIR KUBE_CONTEXT=kind-qos RELEASE=shop NAMESPACE=test D="$BATS_TEST_TMPDIR"
  export REAL_HELM="$(command -v helm)" PATH="$D:$PATH" HELM_REPOSITORY_CONFIG="$D/repos"
  ASSERT="$ENGINE/asserts/qos-class-enforced.sh"
  SCENARIOS="$PROJECT_DIR/chart-test/scenarios/policy"
  INPUT="$D/scenario.yaml"
  cat > "$INPUT" <<'YAML'
id: qos
cluster: {provider: kind}
product: {chart: ./chart, release: shop, namespace: test}
asserts:
  - {type: pods-ready, namespace: test}
  - {type: qos-class-enforced, namespace: test, qos_class: Guaranteed}
YAML
  jq -n '{cpu:"100m",memory:"128Mi"} as $r | {items: ["shop-a","shop-b"] | map({
    metadata:{name:.,namespace:"test",labels:{"app.kubernetes.io/instance":"shop"}},
    spec:{containers:[{name:"app",resources:{requests:$r,limits:$r}}]},
    status:{phase:"Running",qosClass:"Guaranteed"}
  })}' > "$D/list"
  cp -f "$D/list" "$D/pods"
  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$D/log"
[[ "$1 $2" == "--context kind-qos" ]] || exit 90
shift 2
case "$*" in
  "create namespace $NAMESPACE --dry-run=client -o yaml") echo "$NAMESPACE" ;;
  "apply -f -") grep -Fx "$NAMESPACE" ;;
  "apply --server-side --force-conflicts -f "*" --namespace $NAMESPACE")
    [ -f "$5" ] && cp -f "$5" "$D/applied" ;;
  "get ns $NAMESPACE") [ -s "$D/applied" ] ;;
  "-n $NAMESPACE get pods -l app.kubernetes.io/instance=$RELEASE -o json")
    cat "$D/pods"
    exit "${GET_RC:-0}" ;;
  "-n $NAMESPACE create --dry-run=server -f - -o json")
    pod=$(jq -ce 'select(.kind=="Pod" and .apiVersion=="v1" and (.spec.containers|length)==1)')
    echo "$pod" >> "$D/probes"
    cpu=$(jq -r '.spec.containers[0].resources.requests.cpu' <<< "$pod")
    case "$cpu" in
      null)
        if [[ $ASSERT_NAME == best-effort-admission ]]; then
          reason="exceeded quota: best-effort-budget, requested: pods=1, used: pods=1, limited: pods=1"
        else
          [[ ${FAULT:-} != no_defaults ]] || { echo "$pod"; exit 0; }
          jq '.spec.containers[0].resources = {requests:{cpu:"50m",memory:"64Mi"},
            limits:{cpu:"100m",memory:"128Mi"}}' <<< "$pod"
          exit 0
        fi ;;
      10m) reason="minimum cpu usage per Container is 25m, but request is 10m" ;;
      150m) reason="exceeded quota: compute-budget, requested: limits.cpu=150m, used: limits.cpu=100m, limited: limits.cpu=200m" ;;
      50m) [[ ${FAULT:-} != overblock ]] || exit 1; echo "$pod"; exit 0 ;;
      *) exit 91 ;;
    esac
    case "${FAULT:-}" in
      "$cpu") echo "$pod"; exit 0 ;;
      rbac) reason="cannot create resource pods" ;;
      unrelated) reason="exceeded quota: other, requested: limits.cpu=150m" ;;
      offline) echo "connection refused" >&2; exit 1 ;;
    esac
    echo "Error from server (Forbidden): pods \"probe\" is forbidden: $reason" >&2
    exit 1 ;;
  *) exit 92 ;;
esac
STUB
  cat > "$D/helm" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ "$1 $2 $3 $4 $5" == "--kube-context kind-qos upgrade --install $RELEASE" ]]
[[ "$7 $8" == "--namespace $NAMESPACE" ]]
[ -s "$D/applied" ]
echo "install $NAMESPACE" >> "$D/log"
"$REAL_HELM" template "$5" "$6" -n "$8" "${@:13}" > "$D/render"
STUB
  chmod +x "$D/kubectl" "$D/helm"
}

reject_pods() {
  jq "$1" "$D/list" > "$D/pods"
  run "$ASSERT" "$INPUT" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* && "$output" == *"$2"* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
}

@test "QoS is a registered L2 assertion and checks every release Pod in the pinned context" {
  [ -x "$ASSERT" ]
  grep -qx '# DEPTH: L2' "$ASSERT"
  [ "$(yq '.qos-class-enforced' "$ENGINE/asserts/registry.yaml")" = L2 ]
  run "$ASSERT" "$INPUT" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  sed -n 's/^ASSERTION_DETAIL: //p' <<< "$output" |
    jq -e '.qos_class=="Guaranteed" and .pods==["shop-a","shop-b"]'
}

@test "QoS schema requires a known class and namespace, rejects stray fields, preserves custom types" {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema unavailable"
  local schema="$ENGINE/templates/scenario.schema.json" expr
  check-jsonschema --schemafile "$schema" "$INPUT" "$SCENARIOS"/policy-qos-*.yaml
  for expr in 'del(.namespace)' 'del(.qos_class)' '.qos_class="guaranteed"' '.source="rendered"'; do
    yq ".asserts[1] |= ($expr)" "$INPUT" > "$D/bad.yaml"
    run check-jsonschema --schemafile "$schema" "$D/bad.yaml"
    [ "$status" -eq 1 ]
  done
  yq '.asserts[1].type = "my-custom-tier"' "$D/bad.yaml" > "$D/custom.yaml"
  check-jsonschema --schemafile "$schema" "$D/custom.yaml"
}

@test "QoS rejects invalid input before calling kubectl even without schema validation" {
  local expr
  for expr in 'del(.qos_class)' '.qos_class="Gold"' '.namespace="other"'; do
    yq ".asserts[1] |= ($expr)" "$INPUT" > "$D/bad.yaml"
    run "$ASSERT" "$D/bad.yaml" 1
    [ "$status" -ne 0 ]
    [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
  done
  [ ! -f "$D/log" ]
}

@test "QoS rejects an empty or stale list, foreign Pods, failed reads and malformed JSON" {
  reject_pods '.items=[]' "no active"
  reject_pods '.items[].metadata.deletionTimestamp="now"' "no active"
  reject_pods '.items[].status.phase="Succeeded"' "no active"
  reject_pods '.items[1].metadata.namespace="other"' "shop-b"
  reject_pods '.items[1].metadata.labels={}' "shop-b"
  GET_RC=1 reject_pods '.' "cannot read"
  echo broken > "$D/pods"
  run "$ASSERT" "$INPUT" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

@test "QoS fails on a single wrong or absent status even with matching resources" {
  reject_pods '.items[1].status.qosClass="Burstable"' "shop-b"
  reject_pods 'del(.items[1].status.qosClass)' "shop-b"
  yq -i '.asserts[1].qos_class = "BestEffort"' "$INPUT"
  reject_pods '.' "Guaranteed"
}

@test "Guaranteed requires positive equal CPU and memory for app, sidecar and init containers" {
  reject_pods '.items[0].spec.containers[0].resources.limits.cpu="200m"' "app"
  reject_pods '.items[0].spec.containers[0].resources |= (.requests.cpu="0" | .limits.cpu="0")' "app"
  reject_pods '.items[0].spec.containers[0].resources |= del(.requests.memory,.limits.memory)' "app"
  reject_pods '.items[1].spec.containers += [{name:"sidecar"}]' "sidecar"
  reject_pods '.items[1].spec.initContainers=[.items[1].spec.containers[0] |
    .name="init" | .resources.requests.memory="64Mi"]' "init"
  reject_pods '.items[0].spec.containers=[]' "shop-a"
}

@test "Guaranteed compares equivalent quantities and ignores resources outside CPU and memory" {
  jq '.items[].spec.containers[0].resources.limits = {cpu:"0.1",memory:"134217728","ephemeral-storage":"1Gi"}
      | .items[1].spec.initContainers=.items[1].spec.containers' "$D/list" > "$D/pods"
  run "$ASSERT" "$INPUT" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

sample() {
  SCENARIO="$SCENARIOS/policy-qos-$1.yaml"
  RELEASE=$(yq '.product.release' "$SCENARIO")
  NAMESPACE=$(yq '.product.namespace' "$SCENARIO")
  export ASSERT_NAME="$(yq '.asserts[2].name' "$SCENARIO")"
}

@test "Nightly kind installs apply the strict policy in each product namespace before Helm" {
  local tier expected
  for tier in guaranteed burstable best-effort; do
    sample "$tier"
    : > "$D/applied"
    yq -e '.tier=="live" and .cluster.provider=="kind" and (.tags | contains(["nightly"])) and
      .asserts[0].type=="pods-ready" and .asserts[1].type=="qos-class-enforced" and
      .asserts[0].namespace==.product.namespace and .asserts[1].namespace==.product.namespace and
      .asserts[2].type=="smoke-script"' "$SCENARIO"
    bash "$ENGINE/scripts/apply-scenario.sh" "$SCENARIO"
    grep -F -- "--namespace $NAMESPACE" "$D/log"
    yq -o=json 'select(.kind=="Deployment") | .spec.template' "$D/render" |
      jq -s --arg ns "$NAMESPACE" 'map(.metadata.name="sample-pod" | .metadata.namespace=$ns |
        .status.phase="Running") | {items:.}' > "$D/template"
    if [ "$tier" = best-effort ]; then
      expected=BestEffort
      yq -o=json '.' "$D/applied" | jq -se 'length==1 and (.[0] | .kind=="ResourceQuota" and
        .metadata.name=="best-effort-budget" and .spec.scopes==["BestEffort"] and .spec.hard.pods=="1")'
      jq -e '.items[0].spec.containers[0].resources==null' "$D/template"
    else
      yq -o=json '.' "$D/applied" | jq -se '
        any(.[]; .kind=="ResourceQuota" and .metadata.name=="compute-budget" and
          .spec.hard=={"limits.cpu":"200m","requests.cpu":"200m","limits.memory":"256Mi","requests.memory":"256Mi"}) and
        any(.[]; .kind=="LimitRange" and .spec.limits[0]=={type:"Container",min:{cpu:"25m",memory:"32Mi"},
          max:{cpu:"200m",memory:"256Mi"},defaultRequest:{cpu:"50m",memory:"64Mi"},default:{cpu:"100m",memory:"128Mi"}})'
      if [ "$tier" = guaranteed ]; then
        expected=Guaranteed
        jq -e '.items[0].spec.containers[0].resources |
          .requests=={cpu:"100m",memory:"128Mi"} and .limits==.requests' "$D/template"
      else
        expected=Burstable
        jq -e '.items[0].spec.containers[0].resources==null' "$D/template"
        yq -o=json 'select(.kind=="LimitRange") | .spec.limits[0]' "$D/applied" |
          jq --slurpfile pods "$D/template" '. as $lr | $pods[0] | .items[0].spec.containers[0].resources =
            {requests:$lr.defaultRequest, limits:$lr.default}' > "$D/defaulted"
        cp -f "$D/defaulted" "$D/template"
      fi
    fi
    jq --arg qos "$expected" '.items[].status.qosClass=$qos' "$D/template" > "$D/pods"
    "$ASSERT" "$SCENARIO" 1
  done
}

@test "Admission proves defaults, CPU minimum and aggregate quota with server dry runs" {
  local tier
  for tier in guaranteed burstable; do
    sample "$tier"
    : > "$D/probes"
    run bash "$ENGINE/asserts/smoke-script.sh" "$SCENARIO" 2
    [ "$status" -eq 0 ]
    [[ "$output" == *"ASSERTION_DEPTH: L3"* ]]
    jq -se 'map(.spec.containers[0].resources) == [null,
      {requests:{cpu:"10m",memory:"64Mi"},limits:{cpu:"10m",memory:"64Mi"}},
      {requests:{cpu:"150m",memory:"64Mi"},limits:{cpu:"150m",memory:"64Mi"}}]' "$D/probes"
  done
}

@test "Admission rejects missing defaults, admitted violations, unrelated denials and outages" {
  sample burstable
  local fault
  for fault in no_defaults 10m 150m rbac offline unrelated; do
    FAULT="$fault" run bash "$ENGINE/asserts/smoke-script.sh" "$SCENARIO" 2
    [ "$status" -ne 0 ]
    [[ "$output" == *"FAIL:"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
  done
}

@test "BestEffort quota denies a second BestEffort Pod but admits a Pod outside its scope" {
  sample best-effort
  run bash "$ENGINE/asserts/smoke-script.sh" "$SCENARIO" 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L3"* ]]
  jq -se 'map(.spec.containers[0].resources.requests.cpu)==["50m",null]' "$D/probes"
  local fault
  for fault in null overblock rbac unrelated; do
    FAULT="$fault" run bash "$ENGINE/asserts/smoke-script.sh" "$SCENARIO" 2
    [ "$status" -ne 0 ]
    [[ "$output" == *"FAIL:"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
  done
}
