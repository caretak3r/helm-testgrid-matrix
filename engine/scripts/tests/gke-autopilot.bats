#!/usr/bin/env bats
# Static policy contracts and a real Helm render. No admission controller needed.

setup() {
  set -o pipefail
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PACK="$ENGINE/policies/kyverno/gke-autopilot"
  PROJECT_DIR="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT_DIR" ] || PROJECT_DIR="$ENGINE/../../../../examples/sample-product-chart"
  export PROJECT_DIR
  SCENARIO="$PROJECT_DIR/chart-test/scenarios/cloud-native/cloud-native-gke-autopilot.yaml"
  export PATH="$BATS_TEST_TMPDIR:$PATH"
  printf '#!/bin/sh\nexit 99\n' > "$BATS_TEST_TMPDIR/kubectl"
  chmod +x "$BATS_TEST_TMPDIR/kubectl"
}

@test "Autopilot: all three policies enforce only in the scenario namespace" {
  local file ns
  local files=("$PACK"/*.yaml)
  [ "${#files[@]}" -eq 3 ]
  ns=$(yq '.product.namespace' "$SCENARIO")
  [ "$ns" = sample-autopilot ]
  for file in "${files[@]}"; do
    yq -o=json "$file" | jq -es --arg name "$(basename "$file" .yaml)" --arg ns "$ns" '
      length == 1 and (.[0] |
        .apiVersion == "kyverno.io/v1" and .kind == "ClusterPolicy" and
        .metadata.name == $name and .spec.validationFailureAction == "Enforce" and
        (.spec.rules | length == 1) and (.spec.rules[0] |
          .match.any == [{resources: {kinds: ["Pod"], namespaces: [$ns]}}] and
          .exclude == null and .preconditions == null and (.validate.message | length > 0)))'
  done
}

@test "Autopilot: enforce Restricted without host, privilege, capability or seccomp exemptions" {
  yq -o=json '.spec.rules[0].validate.podSecurity' "$PACK/gke-autopilot-pss.yaml" |
    jq -e '. == {level: "restricted", version: "v1.30"}'
}

@test "Autopilot: app and init containers need positive requests and matching limits" {
  local checks resource
  checks=$(yq -o=json '.spec.rules[0].validate.foreach[0]' "$PACK/gke-autopilot-resources.yaml")
  jq -e '.list == "request.object.spec.[containers, initContainers][]"' <<< "$checks"
  for resource in cpu memory '"ephemeral-storage"'; do
    jq -e --arg resource "$resource" --arg zero "'0'" '
      def quantity($side): "to_string(element.resources.\($side).\($resource) || \($zero))";
      .deny.conditions.any |
      any(.key == ("{{ " + quantity("requests") + " }}") and .operator == "LessThanOrEquals" and .value == "0") and
      any(.key == ("{{ subtract(" + quantity("requests") + ", " + quantity("limits") + ") }}") and
        .operator == "NotEquals" and .value == "0")' <<< "$checks"
  done
}

@test "Autopilot: use the Pod CPU to memory ratio and include init storage in both bounds" {
  yq -o=json '.spec.rules[0]' "$PACK/gke-autopilot-bounds.yaml" |
    jq -e --arg zero "'0'" '
      def total($resource; $list):
        "sum(map(&to_string(resources.requests.\($resource) || \($zero)), request.object.spec.\($list)))";
      (.context | map({key:.name, value:.variable.jmesPath}) | from_entries) ==
        {cpu:total("cpu"; "containers"), memory:total("memory"; "containers"),
         storage:total("\"ephemeral-storage\""; "[containers, initContainers][]")} and
      (.validate.deny.conditions.any |
        any(.key == "{{ memory }}" and .operator == "LessThan" and .value == "{{ multiply(cpu, `1073741824`) }}") and
        any(.key == "{{ memory }}" and .operator == "GreaterThan" and .value == "{{ multiply(cpu, `6979321856`) }}") and
        any(.key == "{{ storage }}" and .operator == "LessThan" and .value == "10Mi") and
        any(.key == "{{ storage }}" and .operator == "GreaterThan" and .value == "10Gi"))'
}

@test "Autopilot: GKE stays authored-only and all three render assertions run offline" {
  local type idx
  yq -o=json "$SCENARIO" | jq -e '
    .id == "cloud-native-gke-autopilot" and .tier == "authored-only" and .cluster.provider == "gke" and
    .category == "cloud-native" and .integration == "gke-autopilot" and .product.set == null and
    (.product.namespace as $ns | all(.asserts[]; .namespace == $ns))'
  for type in resources-present security-context host-network; do
    idx=$(yq ".asserts[] | select(.type == \"$type\" and .source == \"rendered\") | key" "$SCENARIO")
    [[ "$idx" =~ ^[0-9]+$ ]]
    bash "$ENGINE/asserts/$type.sh" "$SCENARIO" "$idx"
  done
}

@test "Autopilot: rendered checks catch excess storage and unsafe security overrides" {
  local bad="$BATS_TEST_TMPDIR/overrides.yaml" idx
  yq '.product.set = {
    "resources.requests.ephemeral-storage": "11Gi", "resources.limits.ephemeral-storage": "11Gi",
    "podSecurityContext.runAsNonRoot": false, "securityContext.privileged": true
  }' "$SCENARIO" > "$bad"

  idx=$(yq '.asserts[] | select(.type == "resources-present") | key' "$bad")
  run bash "$ENGINE/asserts/resources-present.sh" "$bad" "$idx"
  [ "$status" -eq 1 ]
  [[ "$output" == *"requests.ephemeral-storage expected=1Gi actual=11Gi"* ]]
  [[ "$output" == *"limits.ephemeral-storage expected=1Gi actual=11Gi"* ]]

  idx=$(yq '.asserts[] | select(.type == "security-context") | key' "$bad")
  run bash "$ENGINE/asserts/security-context.sh" "$bad" "$idx"
  [ "$status" -eq 1 ]
  [[ "$output" == *"runAsNonRoot expected=true actual=false"* ]]
  [[ "$output" == *"privileged expected=false actual=true"* ]]
}

@test "Autopilot: render a non-root sample with explicit resources and aligned ports" {
  helm template sample "$PROJECT_DIR/$(yq '.product.chart' "$SCENARIO")" -n sample-autopilot \
    -f "$PROJECT_DIR/$(yq '.product.values' "$SCENARIO")" |
    yq -o=json | jq -se '
      map({key: .kind, value: .}) | from_entries |
      .Deployment.spec.template.spec as $pod |
      $pod.securityContext.runAsNonRoot == true and $pod.securityContext.seccompProfile.type == "RuntimeDefault" and
      $pod.hostNetwork != true and all($pod.volumes[]?; has("hostPath") | not) and
      .Service.spec.ports[0].targetPort == 8080 and ($pod.containers | length == 1) and
      ($pod.containers[0] |
        (.image | contains("nginx-unprivileged:")) and .ports[0].containerPort == 8080 and
        .livenessProbe.httpGet.port == 8080 and .readinessProbe.httpGet.port == 8080 and
        .securityContext.privileged == false and .securityContext.allowPrivilegeEscalation == false and
        .securityContext.capabilities == {drop:["ALL"]} and
        .resources.requests == {cpu:"500m", memory:"1Gi", "ephemeral-storage":"1Gi"} and
        .resources.limits == .resources.requests)'
}
