#!/usr/bin/env bats
# Static contracts only. No Kyverno binary, API server or remote schemas.

setup() {
  set -o pipefail
  PACK="$BATS_TEST_DIRNAME/../../policies/kyverno"
  BEST="$PACK/best-practices"
  ADMISSION="$PACK/admission"
}

# Use jq for exact comparisons. yq treats Kyverno patterns such as "?*" as globs.
rule() {
  yq -o=json '.spec.rules[0]' "$1"
}

@test "kyverno: each file defines one named ClusterPolicy and validators enforce" {
  local file
  local files=("$PACK"/*.yaml "$BEST"/*.yaml "$ADMISSION"/*.yaml)
  [ "${#files[@]}" -eq 9 ]
  for file in "${files[@]}"; do
    echo "$file"
    yq -o=json "$file" | jq -es --arg name "$(basename "$file" .yaml)" '
      length == 1 and (.[0] |
        .apiVersion == "kyverno.io/v1" and .kind == "ClusterPolicy" and
        .metadata.name == $name and (.spec.rules | length == 1) and
        (.spec.rules[0].name | length > 0) and
        (if $name == "add-networkpolicy" then .spec.rules[0].generate != null
         else .spec.validationFailureAction == "Enforce" and
              (.spec.rules[0].validate.message | length > 0)
         end))'
  done
}

@test "kyverno: the seven render checks need no cluster context or writes" {
  local file
  for file in "$PACK"/*.yaml "$BEST"/*.yaml; do
    rule "$file" | jq -e '.context == null and .generate == null and .mutate == null'
    if [[ "$file" != */disallow-default-namespace.yaml ]]; then
      rule "$file" | jq -e '.match.any[0].resources.kinds == ["Pod"]'
    fi
  done
}

@test "kyverno: baseline and restricted select independent native Pod Security levels" {
  local level
  for level in baseline restricted; do
    rule "$PACK/pss-$level.yaml" | jq -e --arg level "$level" '
      .validate.podSecurity | .level == $level and .version == "latest" and .exclude == null'
  done
}

@test "kyverno: root filesystems must be read-only across all container types" {
  rule "$BEST/require-ro-rootfs.yaml" | jq -e '.validate.foreach[0] |
    .list == "request.object.spec.[containers, initContainers, ephemeralContainers][]" and
    .pattern.securityContext.readOnlyRootFilesystem == true'
}

@test "kyverno: reject implicit and explicit latest even with a registry port" {
  local file="$BEST/disallow-latest-tag.yaml" key regex image
  rule "$file" | jq -e '.validate.foreach[0] |
    .list == "request.object.spec.[containers, initContainers, ephemeralContainers][]" and
    (.deny.conditions.any[0] | .operator == "Equals" and .value == true)'
  key="$(yq '.spec.rules[0].validate.foreach[0].deny.conditions.any[0].key' "$file")"
  regex="${key#*\'}"
  regex="${regex%%\'*}"
  [ "$key" = "{{ regex_match('$regex', element.image) }}" ]
  for image in app app:latest registry:5000/team/app registry:5000/team/app:latest; do
    [[ "$image" =~ $regex ]]
  done
  for image in app:1.2 registry:5000/team/app:stable app:latest-dev app@sha256:abcd; do
    [[ ! "$image" =~ $regex ]]
  done
}

@test "kyverno: each regular container needs at least one health probe" {
  rule "$BEST/require-probes.yaml" | jq -e '.validate.foreach[0] |
    .list == "request.object.spec.containers" and
    (.deny.conditions.all[0] | .key == "{{ keys(element) }}" and .operator == "AllNotIn" and
     (.value | sort) == ["livenessProbe", "readinessProbe", "startupProbe"])'
}

@test "kyverno: request CPU and memory and set a memory limit" {
  rule "$BEST/require-requests-limits.yaml" | jq -e '.validate.pattern.spec.containers[0].resources |
    .requests.cpu == "?*" and .requests.memory == "?*" and .limits.memory == "?*"'
}

@test "kyverno: check the actual workload and service namespace, including omitted namespaces" {
  rule "$BEST/disallow-default-namespace.yaml" | jq -e '
    (.match.any[0].resources.kinds | sort) ==
      ["CronJob", "DaemonSet", "Deployment", "Job", "Pod", "ReplicaSet", "ReplicationController", "Service", "StatefulSet"] and
    (.validate.deny.conditions.any[0] | .operator == "Equals" and .value == "default" and
     (.key | contains("request.namespace") and contains("default")))'
}

@test "kyverno: require a matching budget in the same namespace, not just any budget" {
  rule "$ADMISSION/require-pod-disruption-budget.yaml" | jq -e '
    (.match.any[0].resources.kinds | sort == ["Deployment", "StatefulSet"]) and
    .context[0].name == "matchingBudgets" and
    (.context[0].apiCall |
      .urlPath == "/apis/policy/v1/namespaces/{{ request.namespace }}/poddisruptionbudgets" and
      (.jmesPath | contains("spec.selector.matchLabels && !(spec.selector.matchExpressions)") and
       contains("label_match(spec.selector.matchLabels") and
       contains("request.object.spec.template.metadata.labels") and contains("length(@)"))) and
    (.validate.deny.conditions.any[0] |
      .key == "{{ matchingBudgets }}" and .operator == "LessThan" and .value == 1)'
}

@test "kyverno: only opted-in namespaces receive a synchronized default deny policy" {
  rule "$ADMISSION/add-networkpolicy.yaml" | jq -e '
    (.match.any | length == 1) and
    (.match.any[0].resources | .kinds == ["Namespace"] and
     .selector.matchLabels["helm-testgrid-matrix.io/add-networkpolicy"] == "true") and
    (.generate | .apiVersion == "networking.k8s.io/v1" and .kind == "NetworkPolicy" and
     .namespace == "{{ request.object.metadata.name }}" and .synchronize == true and
     (.data.spec | .podSelector == {} and (.policyTypes | sort == ["Egress", "Ingress"]) and
      .ingress == null and .egress == null))'
}
