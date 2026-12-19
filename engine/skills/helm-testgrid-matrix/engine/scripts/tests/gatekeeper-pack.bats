#!/usr/bin/env bats
# Static pack contracts. No Gatekeeper, cluster or remote schemas.

setup() {
  set -o pipefail
  PACK="$BATS_TEST_DIRNAME/../../policies/gatekeeper"
  BASE="$PACK/pss-baseline.yaml"
  STRICT="$PACK/pss-restricted.yaml"
  BEST="$PACK/best-practices.yaml"
}

policy() {
  yq -o=json '.' "$1" | jq -es --arg kind "$2" '
    map(select(.kind == $kind)) | if length == 1 then .[0].spec else error($kind) end'
}

rego() {
  yq -er '.spec.targets[0].rego' "$PACK/templates/$1.yaml"
}

@test "gatekeeper: eight structural templates register self-contained admission policies" {
  local file
  local files=("$PACK"/templates/*.yaml)
  [ "${#files[@]}" -eq 8 ]
  for file in "${files[@]}"; do
    echo "$file"
    yq -o=json '.' "$file" | jq -es --arg name "$(basename "$file" .yaml)" '
      length == 1 and (.[0] |
        .apiVersion == "templates.gatekeeper.sh/v1" and .kind == "ConstraintTemplate" and
        .metadata.name == $name and (.spec.crd.spec.names.kind | ascii_downcase) == $name and
        .spec.crd.spec.validation.openAPIV3Schema.type == "object" and
        (.spec.targets | length == 1) and (.spec.targets[0] |
          .target == "admission.k8s.gatekeeper.sh" and
          (.rego | startswith("package " + $name + "\n") and contains("violation[{\"msg\":") and
           contains("input.review.object") and (test("data.inventory|http.send") | not))))'
  done
}

@test "gatekeeper: each constraint has a template, deny action and declared parameters" {
  yq -o=json '.' "$PACK"/templates/*.yaml "$BASE" "$STRICT" "$BEST" | jq -es '
    (map(select(.kind == "ConstraintTemplate").spec.crd.spec) |
      INDEX(.names.kind)) as $templates |
    map(select(.kind != "ConstraintTemplate")) |
    length == 10 and (map(.kind) | unique) == ($templates | keys) and
    (map(.metadata.name) | unique | length == 10) and
    all(.[]; .apiVersion == "constraints.gatekeeper.sh/v1beta1" and
      .spec.enforcementAction == "deny" and (.metadata.name | length > 0) and
      ($templates[.kind].validation.openAPIV3Schema as $schema |
       ((.spec.parameters // {}) | keys) as $params |
       ($params - (($schema.properties // {}) | keys)) == [] and
       (($schema.required // []) - $params) == []))'
}

@test "gatekeeper: match rendered controllers, direct Pods and Services by API group" {
  yq -o=json '.' "$BASE" "$STRICT" "$BEST" | jq -es '
    length == 10 and all(.[];
      .spec.match == {kinds: (if .kind == "K8sBlockNodePort" then
        [{apiGroups:[""], kinds:["Service"]}]
      else [
        {apiGroups:[""], kinds:["Pod","ReplicationController"]},
        {apiGroups:["apps"], kinds:["Deployment","StatefulSet","DaemonSet","ReplicaSet"]},
        {apiGroups:["batch"], kinds:["Job","CronJob"]}
      ] end)})'
  local file
  for file in "$PACK"/templates/*.yaml; do
    [[ "$file" != */k8sblocknodeport.yaml ]] || continue
    yq -o=json '.' "$file" | jq -e '.spec.targets[0].rego |
      contains("jobTemplate") and contains("\"template\"") and contains("containers")'
  done
}

@test "gatekeeper: both profiles forbid privileged regular, init and ephemeral containers" {
  local profile
  for profile in "$BASE" "$STRICT"; do
    policy "$profile" K8sPSPPrivilegedContainer
  done
  rego k8spspprivilegedcontainer | grep -F 'securityContext.privileged == true'
  local name
  for name in k8spspprivilegedcontainer k8spspallowedusers k8spspcapabilities k8spspreadonlyrootfilesystem k8sallowedrepos; do
    rego "$name" | grep -F '["containers", "initContainers", "ephemeralContainers"]'
  done
}

@test "gatekeeper: baseline limits additions and restricted requires dropping ALL" {
  policy "$BASE" K8sPSPCapabilities | jq -e '.parameters |
    .requiredDropCapabilities == [] and (.allowedCapabilities | sort) ==
    ["AUDIT_WRITE","CHOWN","DAC_OVERRIDE","FOWNER","FSETID","KILL","MKNOD",
     "NET_BIND_SERVICE","SETFCAP","SETGID","SETPCAP","SETUID","SYS_CHROOT"]'
  policy "$STRICT" K8sPSPCapabilities | jq -e '.parameters |
    .allowedCapabilities == ["NET_BIND_SERVICE"] and .requiredDropCapabilities == ["ALL"]'
  rego k8spspcapabilities | grep -F 'input.parameters.allowedCapabilities'
  rego k8spspcapabilities | grep -F 'input.parameters.requiredDropCapabilities'
  rego k8spspcapabilities | grep -F 'capabilities.add'
  rego k8spspcapabilities | grep -F 'capabilities.drop'
}

@test "gatekeeper: only restricted requires non-root at Pod or container level" {
  yq -o=json '.' "$BASE" | jq -es 'all(.[]; .kind != "K8sPSPAllowedUsers")'
  policy "$STRICT" K8sPSPAllowedUsers | jq -e '.parameters.runAsUser.rule == "MustRunAsNonRoot"'
  rego k8spspallowedusers | grep -F 'input.parameters.runAsUser.rule'
  rego k8spspallowedusers | grep -F 'runAsNonRoot'
  rego k8spspallowedusers | grep -F 'runAsUser == 0'
}

@test "gatekeeper: require read-only roots and CPU and memory limits" {
  policy "$BEST" K8sPSPReadOnlyRootFilesystem
  rego k8spspreadonlyrootfilesystem | grep -F 'not c.securityContext.readOnlyRootFilesystem'
  policy "$BEST" K8sContainerLimits
  rego k8scontainerlimits | grep -F '["cpu", "memory"]'
  rego k8scontainerlimits | grep -F 'value := c.resources.limits[resource]'
  rego k8scontainerlimits | grep -F 'value != null'
  rego k8scontainerlimits | grep -F 'value != ""'
  rego k8scontainerlimits | grep -F 'not has_limit(c, resource)'
}

@test "gatekeeper: require both probes and allow all four handler types" {
  policy "$BEST" K8sRequiredProbes | jq -e '.parameters |
    (.probes | sort) == ["livenessProbe","readinessProbe"] and
    (.probeTypes | sort) == ["exec","grpc","httpGet","tcpSocket"]'
  rego k8srequiredprobes | grep -F 'input.parameters.probes'
  rego k8srequiredprobes | grep -F 'input.parameters.probeTypes'
  rego k8srequiredprobes | grep -F 'is_object(c[probe][handler])'
}

@test "gatekeeper: repository prefixes cannot match a lookalike registry" {
  local repos
  repos="$(policy "$BEST" K8sAllowedRepos | jq -c '.parameters.repos')"
  jq -e 'length > 0 and all(.[]; test("^[a-z0-9.-]+/")) and
    any(.[]; . as $repo | "public.ecr.aws/team/app:1" | startswith($repo)) and
    all(.[]; . as $repo | "public.ecr.aws.example/team/app:1" | startswith($repo) | not)' <<<"$repos"
  rego k8sallowedrepos | grep -F 'startswith(image, input.parameters.repos[_])'
}

@test "gatekeeper: only NodePort Services trigger the service rule" {
  policy "$BEST" K8sBlockNodePort
  rego k8sblocknodeport | grep -F 'input.review.object.spec.type == "NodePort"'
}
