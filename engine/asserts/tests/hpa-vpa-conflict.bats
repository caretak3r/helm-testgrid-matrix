#!/usr/bin/env bats
# kubectl is a stub that serves $D/vpas and $D/hpas; yq and jq are real.
setup() {
  ASSERTS="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export D="$BATS_TEST_TMPDIR" KUBE_CONTEXT=kind-isolated
  export PATH="$D:$PATH"
  cat > "$D/scenario.yaml" <<'YAML'
id: guard
cluster:
  provider: kind
product:
  chart: chart/
  release: shop
  namespace: test
asserts:
  - type: hpa-vpa-conflict
    namespace: test
  - type: hpa-vpa-conflict
    namespace: test
    require_hpa: true
  - type: hpa-vpa-conflict
    namespace: Bad_NS
YAML
  # Default: a Recreate VPA limited to memory and a cpu HPA on the same Deployment.
  vpa '{"updatePolicy":{"updateMode":"Recreate"},"resourcePolicy":{"containerPolicies":[{"containerName":"*","controlledResources":["memory"]}]}}'
  hpa '[{"type":"Resource","resource":{"name":"cpu","target":{"type":"Utilization","averageUtilization":80}}}]'
  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$D/log"
[[ "$1 $2 $3 $4" == "--context kind-isolated -n test" ]] || exit 10
shift 4
[[ $1 == --request-timeout=15s ]] && shift
case "$*" in
  'get verticalpodautoscalers.autoscaling.k8s.io -o json')
    [[ ${CASE:-} != no_crd ]] || { echo 'error: the server does not have a resource type "verticalpodautoscalers"' >&2; exit 1; }
    cat "$D/vpas" ;;
  'get horizontalpodautoscalers.autoscaling -o json') cat "$D/hpas" ;;
  *) echo "unexpected: $*" >&2; exit 11 ;;
esac
STUB
  chmod +x "$D/kubectl"
}

# vpa <spec-json> [target-name]: one VPA on Deployment/<target-name>.
vpa() {
  jq -n --argjson s "$1" --arg t "${2:-shop-web}" \
    '{items:[{metadata:{name:"shop-web"},spec:($s + {targetRef:{apiVersion:"apps/v1",kind:"Deployment",name:$t}})}]}' > "$D/vpas"
}
# hpa <metrics-json> [target-name]
hpa() {
  jq -n --argjson m "$1" --arg t "${2:-shop-web}" \
    '{items:[{metadata:{name:"shop-web"},spec:{scaleTargetRef:{apiVersion:"apps/v1",kind:"Deployment",name:$t},metrics:$m}}]}' > "$D/hpas"
}
check() { run bash "$ASSERTS/hpa-vpa-conflict.sh" "$D/scenario.yaml" "${1:-0}"; }

@test "VPA limited to memory next to a cpu HPA passes" {
  check
  [ "$status" -eq 0 ]
  [[ $output == *"PASS: 1 VerticalPodAutoscaler(s) and 1 HorizontalPodAutoscaler(s)"* ]]
  [[ ${lines[-1]} == "ASSERTION_RESULT: PASS" ]]
}

@test "Recreate VPA on all resources and a cpu HPA fail with both names and the resource" {
  vpa '{"updatePolicy":{"updateMode":"Recreate"}}'
  check
  [ "$status" -eq 1 ]
  [[ $output == *"VerticalPodAutoscaler shop-web (updateMode Recreate) and HorizontalPodAutoscaler shop-web both act on cpu of Deployment/shop-web"* ]]
  [[ $output == *"updateMode to Off"* ]]
  [[ ${lines[-1]} == "ASSERTION_RESULT: FAIL" ]]
}

@test "VPA in Off mode never conflicts" {
  vpa '{"updatePolicy":{"updateMode":"Off"}}'
  check
  [ "$status" -eq 0 ]
}

@test "a VPA without updateMode counts as Auto" {
  vpa '{}'
  check
  [ "$status" -eq 1 ]
  [[ $output == *"(updateMode Auto)"* ]]
}

@test "Initial mode conflicts too" {
  vpa '{"updatePolicy":{"updateMode":"Initial"}}'
  check
  [ "$status" -eq 1 ]
}

@test "a memory ContainerResource metric conflicts with a VPA that controls memory" {
  hpa '[{"type":"ContainerResource","containerResource":{"name":"memory","container":"app","target":{"type":"Utilization","averageUtilization":70}}}]'
  check
  [ "$status" -eq 1 ]
  [[ $output == *"both act on memory of"* ]]
}

@test "an external or pods metric does not conflict" {
  vpa '{"updatePolicy":{"updateMode":"Recreate"}}'
  hpa '[{"type":"External","external":{"metric":{"name":"s0-metrics-api"},"target":{"type":"AverageValue","averageValue":"1"}}}]'
  check
  [ "$status" -eq 0 ]
}

@test "an HPA on another workload does not conflict" {
  vpa '{"updatePolicy":{"updateMode":"Recreate"}}'
  hpa '[{"type":"Resource","resource":{"name":"cpu","target":{"type":"Utilization","averageUtilization":80}}}]' shop-other
  check
  [ "$status" -eq 0 ]
}

@test "a container policy with mode Off does not control cpu" {
  vpa '{"updatePolicy":{"updateMode":"Recreate"},"resourcePolicy":{"containerPolicies":[{"containerName":"*","mode":"Off"}]}}'
  check
  [ "$status" -eq 0 ]
}

@test "no VPA in the namespace fails" {
  echo '{"items":[]}' > "$D/vpas"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"no VerticalPodAutoscaler in namespace test: nothing to guard"* ]]
}

@test "require_hpa fails when there is no HPA and the default passes" {
  echo '{"items":[]}' > "$D/hpas"
  check 1
  [ "$status" -eq 1 ]
  [[ $output == *"no HorizontalPodAutoscaler in namespace test"* ]]
  check 0
  [ "$status" -eq 0 ]
}

@test "a missing VPA CRD fails with a clear message" {
  CASE=no_crd check
  [ "$status" -eq 1 ]
  [[ $output == *"is the VPA CRD installed?"* ]]
}

@test "a missing KUBE_CONTEXT fails before any kubectl call" {
  unset KUBE_CONTEXT
  check
  [ "$status" -eq 1 ]
  [[ $output == *"set KUBE_CONTEXT"* ]]
  [ ! -e "$D/log" ]
}

@test "an invalid namespace and a bad index fail" {
  check 2
  [ "$status" -eq 1 ]
  [[ $output == *"invalid namespace"* ]]
  check x
  [ "$status" -eq 1 ]
  [[ $output == *"invalid assertion index"* ]]
}

@test "an HPA on a StatefulSet with the same name as the VPA Deployment does not conflict" {
  vpa '{"updatePolicy":{"updateMode":"Recreate"}}'
  hpa '[{"type":"Resource","resource":{"name":"cpu","target":{"type":"Utilization","averageUtilization":80}}}]'
  jq '.items[0].spec.scaleTargetRef.kind = "StatefulSet"' "$D/hpas" > "$D/h2" && mv "$D/h2" "$D/hpas"
  check
  [ "$status" -eq 0 ]
}

@test "InPlaceOrRecreate conflicts with a cpu HPA" {
  vpa '{"updatePolicy":{"updateMode":"InPlaceOrRecreate"}}'
  check
  [ "$status" -eq 1 ]
  [[ $output == *"(updateMode InPlaceOrRecreate)"* ]]
}

@test "every conflicting VPA and HPA pair is reported, not only the first" {
  jq -n '{items:[
    {metadata:{name:"a"},spec:{updatePolicy:{updateMode:"Recreate"},targetRef:{kind:"Deployment",name:"a"}}},
    {metadata:{name:"b"},spec:{updatePolicy:{updateMode:"Initial"},targetRef:{kind:"Deployment",name:"b"}}}]}' > "$D/vpas"
  jq -n '{items:[
    {metadata:{name:"ha"},spec:{scaleTargetRef:{kind:"Deployment",name:"a"},metrics:[{type:"Resource",resource:{name:"cpu"}}]}},
    {metadata:{name:"hb"},spec:{scaleTargetRef:{kind:"Deployment",name:"b"},metrics:[{type:"Resource",resource:{name:"memory"}}]}}]}' > "$D/hpas"
  check
  [ "$status" -eq 1 ]
  [[ $output == *"VerticalPodAutoscaler a (updateMode Recreate) and HorizontalPodAutoscaler ha both act on cpu of Deployment/a"* ]]
  [[ $output == *"VerticalPodAutoscaler b (updateMode Initial) and HorizontalPodAutoscaler hb both act on memory of Deployment/b"* ]]
}

@test "one acting container policy is enough when another container policy is Off" {
  vpa '{"updatePolicy":{"updateMode":"Recreate"},"resourcePolicy":{"containerPolicies":[{"containerName":"sidecar","mode":"Off"},{"containerName":"app","controlledResources":["cpu"]}]}}'
  check
  [ "$status" -eq 1 ]
  [[ $output == *"both act on cpu of"* ]]
}

@test "a container policy that names no controlledResources controls cpu and memory" {
  vpa '{"updatePolicy":{"updateMode":"Recreate"},"resourcePolicy":{"containerPolicies":[{"containerName":"*","minAllowed":{"cpu":"10m"}}]}}'
  check
  [ "$status" -eq 1 ]
  [[ $output == *"both act on cpu of"* ]]
}
