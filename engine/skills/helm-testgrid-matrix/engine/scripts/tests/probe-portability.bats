#!/usr/bin/env bats

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  REAL_HELM=$(command -v helm)
  LINKERD_PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/linkerd-live.sh"
  METALLB_PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/metallb-loadbalancer.sh"
  LINKERD_PRIMER="${REPO_ROOT}/engine/skills/helm-testgrid-matrix/references/integrations/service-mesh/linkerd.md"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  STUB_LOG="${WORK_DIR}/commands.log"
  APPLIED_POOL="${WORK_DIR}/applied-pool.yaml"
  mkdir -p "${STUB_DIR}"
  : > "${STUB_LOG}"
  export STUB_LOG APPLIED_POOL
  export PATH="${STUB_DIR}:${PATH}"

  cat > "${STUB_DIR}/openssl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "rand" ]; then
  printf '%016x\n' "$$"
  exit 0
fi

out=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-out" ]; then
    shift
    out="$1"
  fi
  shift
done
[ -n "${out}" ]
printf '%s\n' fixture-certificate > "${out}"
STUB

  cat > "${STUB_DIR}/helm" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ " $* " == *" list "* ]]; then
  printf '%s\n' '[{"name":"linkerd-control-plane","chart":"linkerd-control-plane-1.16.11"}]'
fi
STUB

  cat > "${STUB_DIR}/docker" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'docker %s\n' "$*" >> "${STUB_LOG}"

if [ "$1" = "container" ] && [ "$2" = "inspect" ]; then
  target="$3"
  if [ "${target}" = "${STUB_PROBE_CONTAINER_ID:-probe-not-created}" ]; then
    printf '[{"Config":{"Labels":{"helm-testgrid-matrix.owner":"%s"}},"State":{"ExitCode":%s}}]\n' \
      "${PROBE_OWNER:-${KIND_CLUSTER}}" "${STUB_PROBE_EXIT_CODE:-0}"
  elif [ "${AMBIGUOUS_NODE_NETWORK:-0}" = "1" ]; then
    printf '[{"Config":{"Labels":{"io.x-k8s.kind.cluster":"%s"}},"NetworkSettings":{"Networks":{"%s":{},"other-network":{}}}}]\n' \
      "${KIND_CLUSTER}" "${KIND_NETWORK_NAME}"
  else
    printf '[{"Config":{"Labels":{"io.x-k8s.kind.cluster":"%s"}},"NetworkSettings":{"Networks":{"%s":{"IPAddress":"%s"}}}}]\n' \
      "${KIND_CLUSTER}" "${KIND_NETWORK_NAME}" "${KIND_NODE_IP%/*}"
  fi
elif [ "$1" = "network" ] && [ "$2" = "inspect" ]; then
  [ "${DOCKER_INSPECT_FAIL:-0}" -eq 0 ] || exit 1
  printf '[{"Labels":{"helm-testgrid-matrix.owner":"%s"},"IPAM":{"Config":[{"Subnet":"%s","Gateway":"%s"}]},"Containers":{"node-id":{"Name":"%s","IPv4Address":"%s"}}}]\n' \
    "${NETWORK_OWNER:-${KIND_CLUSTER}}" "${KIND_SUBNET}" "${KIND_GATEWAY}" \
    "${KIND_NODE_NAME}" "${KIND_NODE_IP}"
elif [ "$1" = "create" ]; then
  [ "${DOCKER_CREATE_FAIL:-0}" -eq 0 ] || exit 1
  printf '%s\n' "${STUB_PROBE_CONTAINER_ID}"
elif [ "$1" = "start" ]; then
  printf '%s\n' "${HTTP_CODE:-200}"
  exit "${STUB_DOCKER_START_STATUS:-0}"
elif [ "$1" = "rm" ]; then
  :
else
  exit 1
fi
STUB

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "${STUB_LOG}"
args="$*"

if [ "${PROBE_KIND}" = "linkerd" ]; then
  if [[ "${args}" == *"get nodes"* && "${args}" == *"nodeInfo.architecture"* ]]; then
    printf '%s\n' "${NODE_ARCH}"
  elif [[ "${args}" == *"create serviceaccount ct-linkerd-check-"* ]]; then
    [ "${LINKERD_FAIL_CREATE:-}" != "serviceaccount" ] || exit 1
  elif [[ "${args}" == *"create clusterrolebinding ct-linkerd-check-"* ]]; then
    [ "${LINKERD_FAIL_CREATE:-}" != "clusterrolebinding" ] || exit 1
  elif [[ "${args}" == *"run ct-linkerd-check-"* ]]; then
    [ "${LINKERD_FAIL_CREATE:-}" != "pod" ] || exit 1
  elif [[ "${args}" == *"logs ct-linkerd-check-"* ]]; then
    printf '%s\n' "${CHECK_LOG_TEXT:-Status check results are √}"
  elif [[ "${args}" == *"get pod ct-linkerd-check-"* ]]; then
    printf '%s\n' "${CHECK_PHASE:-Succeeded}"
  elif [[ "${args}" == *"get mutatingwebhookconfiguration"* ]]; then
    printf '%s\n' mutatingwebhookconfiguration.admissionregistration.k8s.io/linkerd-proxy-injector-webhook-config
  elif [[ "${args}" == *"get ns "* && "${args}" == *"-o yaml"* ]]; then
    printf '%s\n' 'apiVersion: v1' 'kind: Namespace' 'metadata:' '  name: sample'
  elif [[ "${args}" == *"get ns "* ]]; then
    printf '%s\n' enabled
  elif [[ "${args}" == *"get pods"* && "${args}" == *"app.kubernetes.io/instance="* && "${args}" == *"-o yaml"* ]]; then
    printf '%s\n' 'apiVersion: v1' 'items:' '  - metadata:' '      name: sample-pod'
  elif [[ "${args}" == *"-n linkerd get pods"* && "${args}" == *"status.conditions"* ]]; then
    printf '%s\n' 'True True True'
  elif [[ "${args}" == *"-n linkerd get pods"* && "${args}" == *"-o json"* ]]; then
    printf '%s\n' '{"items":[]}'
  elif [[ "${args}" == *"get deploy -l app.kubernetes.io/instance="* && "${args}" == *"metadata.name"* ]]; then
    [ -z "${RELEASE_DEPLOYMENTS-sample}" ] || printf '%s\n' "${RELEASE_DEPLOYMENTS-sample}"
  elif [[ "${args}" == *"get deploy -l app.kubernetes.io/instance="* && "${args}" == *"-o name"* ]]; then
    printf '%s\n' deployment.apps/sample
  elif [[ "${args}" == *"get deployment.apps/sample"* ]]; then
    printf '%s\n' '{"app":"sample"}'
  elif [[ "${args}" == *"get deploy sample"* ]]; then
    printf '%s\n' '{"app":"sample"}'
  elif [[ "${args}" == *"get pods"* && "${args}" == *"field-selector=status.phase=Running"* ]]; then
    if [[ "${args}" == *"-o jsonpath"* ]]; then
      printf '%s\n' sample-pod
    else
      printf '%s\n' '{"items":[{"metadata":{"name":"sample-pod"}}]}'
    fi
  elif [[ "${args}" == *"get pod sample-pod"* ]]; then
    printf '%s\n' 'app linkerd-proxy'
  fi
  exit 0
fi

if [[ "${args}" == *"get nodes"* && "${args}" == *"metadata.name"* ]]; then
  printf '%s\n' "${KIND_NODE_NAME}"
elif [[ "${args}" == *"apply -f -"* ]]; then
  cat > "${APPLIED_POOL}"
elif [[ "${args}" == *"get ipaddresspool chart-test-pool"* ]]; then
  printf '%s\n' ipaddresspool.metallb.io/chart-test-pool
elif [[ "${args}" == *"get l2advertisement chart-test-l2"* ]]; then
  [ "${L2_GET_FAIL:-0}" -eq 0 ] || exit 1
  printf '%s\n' "${L2_POOLS:-chart-test-pool}"
elif [[ "${args}" == *"-n ${NAMESPACE} wait pod "* ]]; then
  while [ "$#" -gt 0 ] && [ "$1" != "-l" ]; do shift; done
  [ "$#" -ge 2 ] || exit 1
  jq -ne --arg selector "$2" --arg release "${RELEASE}" '
    {"app.kubernetes.io/instance": $release} as $labels
    | ($selector | split("=")) as $parts
    | ($parts | length) == 2 and ($labels | has($parts[0]))
      and $labels[$parts[0]] == $parts[1]
  ' >/dev/null
elif [[ "${args}" == *"get svc "* && "${args}" == *"spec.type"* ]]; then
  printf '%s\n' LoadBalancer
elif [[ "${args}" == *"get svc "* && "${args}" == *"status.loadBalancer"* ]]; then
  printf '%s\n' "${STUB_LB_IP}"
elif [[ "${args}" == *"get svc "* && "${args}" == *"-o yaml"* ]]; then
  printf '%s\n' 'kind: Service'
fi
STUB

  cat > "${STUB_DIR}/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

  chmod +x "${STUB_DIR}/openssl" "${STUB_DIR}/helm" "${STUB_DIR}/docker" \
    "${STUB_DIR}/kubectl" "${STUB_DIR}/sleep"
}

teardown() {
  rm -rf "${WORK_DIR}"
}

make_artifacts_dir() {
  local name="$1"
  mkdir -p "${WORK_DIR}/${name}/artifacts/manifests"
  printf '%s\n' "${WORK_DIR}/${name}/artifacts"
}
run_linkerd() {
  local artifacts="$1"
  shift
  run env PROBE_KIND=linkerd NODE_ARCH=arm64 CHECK_PHASE=Succeeded \
    ARTIFACTS_DIR="${artifacts}" RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= \
    "$@" bash "${LINKERD_PROBE}"
}

run_metallb() {
  local cluster="$1" subnet="$2" gateway="$3" node_ip="$4" lb_ip="$5"
  shift 5
  run env PROBE_KIND=metallb CLUSTER_NAME="${cluster}" \
    KIND_EXPERIMENTAL_DOCKER_NETWORK="${cluster}" KIND_NETWORK_NAME="${cluster}" \
    KIND_CLUSTER="${cluster}" KIND_NODE_NAME="${cluster}-control-plane" \
    KIND_SUBNET="${subnet}" KIND_GATEWAY="${gateway}" KIND_NODE_IP="${node_ip}" \
    STUB_LB_IP="${lb_ip}" L2_POOLS=chart-test-pool \
    STUB_PROBE_CONTAINER_ID=0123456789abcdef0123456789abcdef \
    RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= "$@" bash "${METALLB_PROBE}"
}


@test "Linkerd probe selects arm64 and amd64 assets and captures only current artifacts" {
  local stale_root current_artifacts arch check_log
  stale_root="${WORK_DIR}/stale-project"
  mkdir -p "${stale_root}/chart-test/reports/scenario-service-mesh-linkerd-live-old/artifacts/manifests"
  printf '%s\n' stale > "${stale_root}/chart-test/reports/scenario-service-mesh-linkerd-live-old/artifacts/manifests/pods.yaml"
  check_log=$(printf 'Status check results are √\n'; printf '%050000d\n' 0)

  for arch in arm64 amd64; do
    : > "${STUB_LOG}"
    current_artifacts=$(make_artifacts_dir "current-${arch}")
    run_linkerd "${current_artifacts}" NODE_ARCH="${arch}" CHECK_LOG_TEXT="${check_log}" \
      PROJECT_DIR="${stale_root}"

    [ "${status}" -eq 0 ] || {
      printf '%s\n' "${output}" >&2
      false
    }
    [[ "${output}" == *"Linkerd CLI target: linux-${arch}"* ]]
    grep -Fq "linkerd2-cli-stable-2.14.10-linux-${arch}" "${STUB_LOG}"
    grep -Fq 'name: sample-pod' "${current_artifacts}/manifests/pods.yaml"
    grep -Fq 'name: sample' "${current_artifacts}/manifests/namespace.yaml"
  done

  [ "$(cat "${stale_root}/chart-test/reports/scenario-service-mesh-linkerd-live-old/artifacts/manifests/pods.yaml")" = stale ]
}

@test "Linkerd probe scopes rollouts and checks to the requested release" {
  local artifacts
  artifacts=$(make_artifacts_dir release-scope)

  run_linkerd "${artifacts}" RELEASE_DEPLOYMENTS=sample

  [ "${status}" -eq 0 ]
  grep -Fq 'get deploy -l app.kubernetes.io/instance=sample' "${STUB_LOG}"
  grep -Fq 'rollout restart deployment/sample' "${STUB_LOG}"
  [ "$(grep -Fc 'rollout restart deployment/unrelated' "${STUB_LOG}" || true)" -eq 0 ]
}

@test "Linkerd probe fails when the release has no deployments" {
  local artifacts
  artifacts=$(make_artifacts_dir empty-release)

  run_linkerd "${artifacts}" RELEASE_DEPLOYMENTS=

  [ "${status}" -ne 0 ]
  [[ "${output}" == *"no deployments found for release sample"* ]]
  [ "$(grep -Fc 'rollout restart' "${STUB_LOG}" || true)" -eq 0 ]
}

@test "Linkerd probe uses one invocation-unique name and cleans only created resources" {
  local artifacts sa_name crb_name pod_name
  artifacts=$(make_artifacts_dir unique-resources)

  run_linkerd "${artifacts}"

  [ "${status}" -eq 0 ]
  sa_name=$(sed -n 's/.*create serviceaccount \(ct-linkerd-check-[^ ]*\).*/\1/p' "${STUB_LOG}")
  crb_name=$(sed -n 's/.*create clusterrolebinding \(ct-linkerd-check-[^ ]*\).*/\1/p' "${STUB_LOG}")
  pod_name=$(sed -n 's/.*run \(ct-linkerd-check-[^ ]*\).*/\1/p' "${STUB_LOG}")
  [ -n "${sa_name}" ]
  [ "${sa_name}" = "${crb_name}" ]
  [ "${sa_name}" = "${pod_name}" ]
  grep -Fq "delete pod ${pod_name}" "${STUB_LOG}"
  grep -Fq "delete clusterrolebinding ${crb_name}" "${STUB_LOG}"
  grep -Fq "delete serviceaccount ${sa_name}" "${STUB_LOG}"
  [ "$(grep -Fc 'ct-linkerd-live-check' "${STUB_LOG}" || true)" -eq 0 ]
  [ "$(grep -Ec 'delete (clusterrolebinding|serviceaccount) ct-linkerd-check($| )' "${STUB_LOG}" || true)" -eq 0 ]
}

@test "Linkerd probe create failures cannot pass and clean only successful RBAC creates" {
  local artifacts failure name
  for failure in serviceaccount clusterrolebinding pod; do
    : > "${STUB_LOG}"
    artifacts=$(make_artifacts_dir "create-${failure}")
    run_linkerd "${artifacts}" LINKERD_FAIL_CREATE="${failure}"

    [ "${status}" -ne 0 ]
    [ "$(grep -Fc 'PASS: Linkerd LIVE service mesh integration verified' <<< "${output}" || true)" -eq 0 ]
    if [ "${failure}" = "clusterrolebinding" ] || [ "${failure}" = "pod" ]; then
      name=$(sed -n 's/.*create serviceaccount \(ct-linkerd-check-[^ ]*\).*/\1/p' "${STUB_LOG}")
      grep -Fq "delete serviceaccount ${name}" "${STUB_LOG}"
    fi
    if [ "${failure}" = "pod" ]; then
      name=$(sed -n 's/.*create clusterrolebinding \(ct-linkerd-check-[^ ]*\).*/\1/p' "${STUB_LOG}")
      grep -Fq "delete clusterrolebinding ${name}" "${STUB_LOG}"
      [ "$(grep -Fc "delete pod ${name}" "${STUB_LOG}" || true)" -eq 0 ]
    fi
  done
}

@test "Linkerd probe requires both successful pod exit and exact success result" {
  local artifacts
  artifacts=$(make_artifacts_dir strict-check)

  run_linkerd "${artifacts}" CHECK_PHASE=Failed CHECK_LOG_TEXT='Status check results are √'
  [ "${status}" -ne 0 ]

  : > "${STUB_LOG}"
  run_linkerd "${artifacts}" CHECK_PHASE=Succeeded CHECK_LOG_TEXT='Status check results are x'
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"linkerd check --proxy -n sample did not pass"* ]]
}

@test "Linkerd probe rejects unsupported node architecture before creating check resources" {
  local artifacts
  artifacts=$(make_artifacts_dir unsupported-arch)

  run_linkerd "${artifacts}" NODE_ARCH=s390x

  [ "${status}" -ne 0 ]
  [[ "${output}" == *"unsupported Kubernetes node architecture"* ]]
  [[ "${output}" == *"s390x"* ]]
  [ "$(grep -Fc 'create serviceaccount ct-linkerd-check-' "${STUB_LOG}" || true)" -eq 0 ]
}

@test "Linkerd probe fails before cluster access without current artifact path" {
  run env PROBE_KIND=linkerd NODE_ARCH=arm64 ARTIFACTS_DIR= KUBE_CONTEXT= \
    bash "${LINKERD_PROBE}"

  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ARTIFACTS_DIR must point to the current scenario"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "Linkerd primer renders executable RBAC and does not delete an uncreated check pod" {
  local chart rendered role binding service_account pod required_permissions
  local role_name service_account_name service_account_namespace probe_script
  chart="${WORK_DIR}/linkerd-primer-chart"
  rendered="${WORK_DIR}/linkerd-primer-rendered.yaml"
  role="${WORK_DIR}/cluster-role.json"
  binding="${WORK_DIR}/cluster-role-binding.json"
  service_account="${WORK_DIR}/service-account.json"
  pod="${WORK_DIR}/pod.json"
  probe_script="${WORK_DIR}/primer-probe.sh"
  mkdir -p "${chart}/templates"
  printf '%s\n' 'apiVersion: v2' 'name: primer-test' 'version: 0.1.0' > "${chart}/Chart.yaml"
  awk '
    /^## Standard helm-test pattern$/ { section = 1; next }
    section && /^```yaml$/ { fence = 1; next }
    fence && /^```$/ { exit }
    fence { print }
  ' "${LINKERD_PRIMER}" > "${chart}/templates/linkerd-test.yaml"

  run "${REAL_HELM}" template sample "${chart}" --namespace sample \
    --set chartTestSwarm.enabled=true
  [ "${status}" -eq 0 ] || {
    printf '%s\n' "${output}" >&2
    false
  }
  printf '%s\n' "${output}" > "${rendered}"

  yq eval-all -o=json 'select(.kind == "ClusterRole")' "${rendered}" > "${role}"
  yq eval-all -o=json 'select(.kind == "ClusterRoleBinding")' "${rendered}" > "${binding}"
  yq eval-all -o=json 'select(.kind == "ServiceAccount")' "${rendered}" > "${service_account}"
  yq eval-all -o=json 'select(.kind == "Pod")' "${rendered}" > "${pod}"

  required_permissions='[
    {"group":"","resource":"nodes","verbs":["list"]},
    {"group":"","resource":"namespaces","verbs":["get","patch"]},
    {"group":"","resource":"pods","verbs":["create","delete","get","list","watch"]},
    {"group":"","resource":"pods/log","verbs":["get"]},
    {"group":"","resource":"configmaps","verbs":["get","list"]},
    {"group":"","resource":"endpoints","verbs":["list","watch"]},
    {"group":"","resource":"services","verbs":["list","watch"]},
    {"group":"","resource":"serviceaccounts","verbs":["get","list"]},
    {"group":"","resource":"secrets","verbs":["get"]},
    {"group":"apps","resource":"deployments","verbs":["get","list","patch","watch"]},
    {"group":"apps","resource":"daemonsets","verbs":["get"]},
    {"group":"rbac.authorization.k8s.io","resource":"clusterroles","verbs":["get","list"]},
    {"group":"rbac.authorization.k8s.io","resource":"clusterrolebindings","verbs":["get","list"]},
    {"group":"rbac.authorization.k8s.io","resource":"roles","verbs":["list"]},
    {"group":"rbac.authorization.k8s.io","resource":"rolebindings","verbs":["list"]},
    {"group":"admissionregistration.k8s.io","resource":"mutatingwebhookconfigurations","verbs":["get","list"]},
    {"group":"admissionregistration.k8s.io","resource":"validatingwebhookconfigurations","verbs":["get","list"]},
    {"group":"apiextensions.k8s.io","resource":"customresourcedefinitions","verbs":["get"]},
    {"group":"apiregistration.k8s.io","resource":"apiservices","verbs":["get"]},
    {"group":"authorization.k8s.io","resource":"selfsubjectaccessreviews","verbs":["create"]},
    {"group":"discovery.k8s.io","resource":"endpointslices","verbs":["list"]},
    {"group":"linkerd.io","resource":"serviceprofiles","verbs":["list"]},
    {"group":"policy.linkerd.io","resource":"servers","verbs":["list"]}
  ]'
  jq -e --argjson required "${required_permissions}" '
    . as $role |
    all($required[];
      . as $need |
      any($role.rules[];
        . as $rule |
        (($rule.apiGroups // []) | index($need.group)) != null and
        (($rule.resources // []) | index($need.resource)) != null and
        all($need.verbs[];
          . as $verb | (($rule.verbs // []) | index($verb)) != null
        )
      )
    )
  ' "${role}" >/dev/null
  jq -e '
    all(.rules[];
      ((.apiGroups // []) | index("*")) == null and
      ((.resources // []) | index("*")) == null and
      ((.verbs // []) | index("*")) == null
    )
  ' "${role}" >/dev/null
  jq -e --argjson required '[
    "linkerd-policy-validator-k8s-tls",
    "linkerd-proxy-injector-k8s-tls",
    "linkerd-proxy-injector-tls",
    "linkerd-sp-validator-k8s-tls",
    "linkerd-sp-validator-tls"
  ]' '
    . as $role |
    any($role.rules[];
      . as $rule |
      (($rule.apiGroups // []) | index("")) != null and
      (($rule.resources // []) | index("secrets")) != null and
      (($rule.verbs // []) | index("get")) != null and
      all($required[];
        . as $name | (($rule.resourceNames // []) | index($name)) != null
      )
    )
  ' "${role}" >/dev/null

  role_name=$(jq -r '.metadata.name' "${role}")
  service_account_name=$(jq -r '.metadata.name' "${service_account}")
  service_account_namespace=$(jq -r '.metadata.namespace' "${service_account}")
  jq -e --arg role "${role_name}" --arg sa "${service_account_name}" \
    --arg ns "${service_account_namespace}" '
      .roleRef.kind == "ClusterRole" and
      .roleRef.name == $role and
      any(.subjects[];
        .kind == "ServiceAccount" and .name == $sa and .namespace == $ns
      )
    ' "${binding}" >/dev/null
  jq -e --arg sa "${service_account_name}" \
    '.spec.serviceAccountName == $sa' "${pod}" >/dev/null

  yq eval-all -r 'select(.kind == "Pod") | .spec.containers[0].args[0]' \
    "${rendered}" > "${probe_script}"
  cat > "${STUB_DIR}/cat" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "/proc/sys/kernel/random/uuid" ]; then
  printf '%s\n' 01234567-89ab-cdef-0123-456789abcdef
else
  /bin/cat "$@"
fi
STUB
  chmod +x "${STUB_DIR}/cat"
  : > "${STUB_LOG}"
  run env PROBE_KIND=linkerd NODE_ARCH=arm64 LINKERD_FAIL_CREATE=pod \
    CHECK_PHASE=Succeeded RELEASE_DEPLOYMENTS=sample sh "${probe_script}"

  [ "${status}" -ne 0 ]
  [ "$(grep -Fc 'run ct-linkerd-check-' "${STUB_LOG}" || true)" -eq 1 ]
  [ "$(grep -Fc 'delete pod ct-linkerd-check-' "${STUB_LOG}" || true)" -eq 0 ]
}

@test "MetalLB probe configures nonoverlapping pools on separate owned networks" {
  local pool_a pool_b
  run_metallb helm-testgrid-matrix-a 172.20.0.0/16 172.20.0.1 172.20.0.2/16 172.20.255.200
  [ "${status}" -eq 0 ] || {
    printf '%s\n' "${output}" >&2
    false
  }
  pool_a=$(grep -F -- '- "' "${APPLIED_POOL}")
  [[ "${pool_a}" == *"172.20.255.200-172.20.255.215"* ]]

  : > "${STUB_LOG}"
  run_metallb helm-testgrid-matrix-b 172.21.0.0/16 172.21.0.1 172.21.0.2/16 172.21.255.200
  [ "${status}" -eq 0 ]
  pool_b=$(grep -F -- '- "' "${APPLIED_POOL}")
  [[ "${pool_b}" == *"172.21.255.200-172.21.255.215"* ]]
  [ "${pool_a}" != "${pool_b}" ]
}

@test "MetalLB probe configures a safe pool inside an owned /24 network" {
  run_metallb helm-testgrid-matrix-c 192.168.50.0/24 192.168.50.1 \
    192.168.50.200/24 192.168.50.201

  [ "${status}" -eq 0 ] || {
    printf '%s\n' "${output}" >&2
    false
  }
  grep -Fq -- '- "192.168.50.201-192.168.50.216"' "${APPLIED_POOL}"
  [ "$(grep -Fc -- '- "192.168.50.200-' "${APPLIED_POOL}" || true)" -eq 0 ]
}

@test "MetalLB probe rejects shared unowned and ambiguous networks before allocation" {
  run env PROBE_KIND=metallb CLUSTER_NAME=kind KIND_EXPERIMENTAL_DOCKER_NETWORK=kind \
    RELEASE=sample NAMESPACE=sample KUBE_CONTEXT= bash "${METALLB_PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"invocation-exclusive bridge"* ]]

  : > "${STUB_LOG}"
  run_metallb helm-testgrid-matrix-d 172.22.0.0/16 172.22.0.1 \
    172.22.0.2/16 172.22.255.200 NETWORK_OWNER=another-cluster
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"is not owned by cluster"* ]]

  : > "${STUB_LOG}"
  run_metallb helm-testgrid-matrix-e 172.23.0.0/16 172.23.0.1 \
    172.23.0.2/16 172.23.255.200 AMBIGUOUS_NODE_NETWORK=1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ambiguous or unexpected Docker network"* ]]
  [ "$(grep -Fc 'apply -f -' "${STUB_LOG}" || true)" -eq 0 ]
  [ ! -s "${APPLIED_POOL}" ]
}

@test "MetalLB probe rejects stale L2Advertisement pool membership" {
  run_metallb helm-testgrid-matrix-f 172.24.0.0/16 172.24.0.1 \
    172.24.0.2/16 172.24.255.200 L2_POOLS='old-pool chart-test-pool-stale'

  [ "${status}" -ne 0 ]
  [[ "${output}" == *"does not reference chart-test-pool"* ]]
  [ "$(grep -Fc 'docker create ' "${STUB_LOG}" || true)" -eq 0 ]
}

@test "MetalLB probe requires successful external Docker execution and exact cleanup" {
  run_metallb helm-testgrid-matrix-g 192.168.70.0/24 192.168.70.1 \
    192.168.70.2/24 192.168.70.200

  [ "${status}" -eq 0 ]
  grep -Fq 'docker create --network helm-testgrid-matrix-g' "${STUB_LOG}"
  grep -Fq -- '--entrypoint curl quay.io/curl/curl:8.20.0 -sS' "${STUB_LOG}"
  [ "$(grep -Fc 'quay.io/curl/curl:8.20.0 curl' "${STUB_LOG}" || true)" -eq 0 ]
  grep -Fq 'docker start --attach 0123456789abcdef0123456789abcdef' "${STUB_LOG}"
  grep -Fq 'docker rm -f 0123456789abcdef0123456789abcdef' "${STUB_LOG}"
  [ "$(grep -Fc 'kubectl -n sample run' "${STUB_LOG}" || true)" -eq 0 ]
  [ "$(grep -Fc -- '--name' "${STUB_LOG}" || true)" -eq 0 ]

  : > "${STUB_LOG}"
  run_metallb helm-testgrid-matrix-g 192.168.70.0/24 192.168.70.1 \
    192.168.70.2/24 192.168.70.200 STUB_PROBE_EXIT_CODE=7 HTTP_CODE=200
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"container: 7"* ]]
  grep -Fq 'docker rm -f 0123456789abcdef0123456789abcdef' "${STUB_LOG}"
}

@test "MetalLB probe rejects unsupported subnets and out-of-pool allocations" {
  local subnet
  for subnet in 172.20.16.0/20 192.168.50.0/29; do
    : > "${STUB_LOG}"
    : > "${APPLIED_POOL}"
    run_metallb helm-testgrid-matrix-h "${subnet}" 172.20.16.1 \
      172.20.16.2/20 172.20.16.3

    [ "${status}" -ne 0 ]
    [[ "${output}" == *"supports /16 and /24"* ]]
    [ ! -s "${APPLIED_POOL}" ]
    [ "$(grep -Fc 'apply -f -' "${STUB_LOG}" || true)" -eq 0 ]
  done

  : > "${STUB_LOG}"
  run_metallb helm-testgrid-matrix-i 192.168.60.0/24 192.168.60.1 \
    192.168.60.2/24 192.168.60.50
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"did not assign an IP from 192.168.60.200-192.168.60.215"* ]]
  [ "$(grep -Fc 'docker create ' "${STUB_LOG}" || true)" -eq 0 ]
}
