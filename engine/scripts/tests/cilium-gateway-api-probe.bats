#!/usr/bin/env bats
# Hermetic tests for the Cilium Gateway API live probe. kubectl and sleep are
# stubbed; each test drives the stub with env vars that describe the cluster
# evidence and asserts the probe PASSes or FAILs on it.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/cilium-gateway-api-basic.sh"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  STUB_LOG="${WORK_DIR}/kubectl.log"
  POD_DIR="${WORK_DIR}/pods"
  mkdir -p "${STUB_DIR}" "${POD_DIR}" "${WORK_DIR}/artifacts"
  : > "${STUB_LOG}"
  export STUB_LOG POD_DIR
  export PATH="${STUB_DIR}:${PATH}"
  export ARTIFACTS_DIR="${WORK_DIR}/artifacts"
  export NAMESPACE=sample RELEASE=sample KUBE_CONTEXT=kind-helm-testgrid-matrix-gateway-test
  export CILIUM_GW_WAIT_ATTEMPTS=1 CILIUM_GW_WAIT_SLEEP=0 CILIUM_GW_REQUEST_ATTEMPTS=2

  cat > "${STUB_DIR}/sleep" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf 'kubectl %s\n' "$*" >> "${STUB_LOG}"
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --context|-n) shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
verb="$1"; kind="${2:-}"; name="${3:-}"
gw="sample-catalog-api"
addr="${GW_ADDR-198.51.100.240}"

case "${verb} ${kind}" in
  "get crd")
    case " ${MISSING_CRDS:-} " in *" ${name} "*) exit 1 ;; esac
    jq -n --arg n "${name}" --arg b "${CRD_BUNDLE-v1.4.1}" --arg t "${CRD_CREATED-2026-12-26T14:27:38Z}" \
      '{metadata:{name:$n,creationTimestamp:$t,annotations:{"gateway.networking.k8s.io/bundle-version":$b,"gateway.networking.k8s.io/channel":"standard"}}}'
    ;;
  "get pod")
    if [ "${name}" = "-l" ]; then
      [ "${OP_COUNT-1}" = "0" ] && { echo '{"items":[]}'; exit 0; }
      jq -n --arg t "${OP_START-2026-12-26T14:27:39Z}" '{items:[{status:{startTime:$t}}]}'
    else
      printf '%s' "${POD_PHASE-Succeeded}"
    fi
    ;;
  "get gatewayclass")
    [ "${GC_MISSING:-}" = "1" ] && exit 1
    jq -n --arg c "${GC_CONTROLLER-io.cilium/gateway-controller}" --arg a "${GC_ACCEPTED-True}" --arg o "${GC_OWNER-cilium}" \
      '{metadata:{annotations:(if $o == "" then {} else {"meta.helm.sh/release-name":$o} end)},
        spec:{controllerName:$c},status:{conditions:[{type:"Accepted",status:$a}]}}'
    ;;
  "get httproute")
    if [ "${name}" = "-l" ]; then
      [ "${ROUTE_COUNT-1}" = "0" ] && { echo '{"items":[]}'; exit 0; }
      jq -n --arg g "${gw}" --arg h "${ROUTE_HOSTNAME-catalog.cilium.example.test}" \
        '{items:[{metadata:{name:$g},spec:{parentRefs:[{name:$g,sectionName:"http"}],hostnames:[$h],
          rules:[{matches:[{path:{type:"PathPrefix",value:"/api"}}]}]}}]}'
    else
      jq -n --arg g "${gw}" --arg c "${ROUTE_CONTROLLER-io.cilium/gateway-controller}" \
        --arg a "${ROUTE_ACCEPTED-True}" --arg r "${ROUTE_RESOLVED-True}" \
        '{status:{parents:[{controllerName:$c,parentRef:{name:$g},
          conditions:[{type:"Accepted",status:$a},{type:"ResolvedRefs",status:$r}]}]}}'
    fi
    ;;
  "get gateway")
    jq -n --arg p "${GW_PROGRAMMED-True}" --arg lp "${LISTENER_PROGRAMMED-True}" --arg a "${addr}" \
      '{spec:{gatewayClassName:"cilium"},status:{conditions:[{type:"Programmed",status:$p}],
        addresses:(if $a == "" then [] else [{type:"IPAddress",value:$a}] end),
        listeners:[{name:"http",conditions:[{type:"Programmed",status:$lp}]}]}}'
    ;;
  "get service")
    [ "${SVC_COUNT-1}" = "0" ] && { echo '{"items":[]}'; exit 0; }
    jq -n --arg t "${SVC_TYPE-LoadBalancer}" --arg i "${SVC_INGRESS-${addr}}" \
      '{items:[{metadata:{name:"cilium-gateway-sample-catalog-api"},
        spec:{type:$t,clusterIP:"10.96.10.20",ports:[{port:80}]},
        status:{loadBalancer:{ingress:(if $i == "" then [] else [{ip:$i}] end)}}}]}'
    ;;
  "run "*)
    pod="${kind}"
    host=""
    for ((i = 1; i <= $#; i++)); do
      if [ "${!i}" = "-H" ]; then
        j=$((i + 1)); host="${!j#Host: }"
      fi
    done
    printf '%s\n' "${host}" > "${POD_DIR}/${pod}"
    ;;
  "logs "*)
    host=$(cat "${POD_DIR}/${kind}")
    if [ "${host}" = "catalog.cilium.example.test" ]; then
      printf '%s\n\nHTTP_STATUS:%s\n' "${MATCH_BODY-catalog-api cilium-l3-proof routed-by=cilium-gateway-api}" "${MATCH_STATUS-200}"
    else
      printf '%s\n\nHTTP_STATUS:%s\n' "${NOMATCH_BODY-<html>404 Not Found</html>}" "${NOMATCH_STATUS-404}"
    fi
    ;;
  "delete pod")
    ;;
  *)
    echo "unexpected kubectl call: $*" >&2
    exit 1
    ;;
esac
STUB
  chmod +x "${STUB_DIR}/kubectl" "${STUB_DIR}/sleep"
}

teardown() {
  rm -rf "${WORK_DIR}"
}

@test "cilium-gateway-api probe: PASS on correct Cilium evidence and writes artifacts" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: HTTP 200 body='catalog-api cilium-l3-proof routed-by=cilium-gateway-api' via Cilium Gateway 198.51.100.240"* ]]
  [[ "${output}" == *"PASS: non-matching host returned 404"* ]]
  [[ "${output}" == *"ASSERTION_DEPTH: L3"* ]]
  [ -s "${ARTIFACTS_DIR}/cilium-gateway-api/response-match.txt" ]
  [ -s "${ARTIFACTS_DIR}/cilium-gateway-api/response-nomatch.txt" ]
  [ -s "${ARTIFACTS_DIR}/cilium-gateway-api/gateway.json" ]
}

@test "cilium-gateway-api probe: only creates uniquely named pods and deletes each one" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  created=$(grep -c ' run cilium-gw-probe-[0-9a-f]\{8\}-' "${STUB_LOG}")
  [ "${created}" -eq 2 ]
  checked=0
  while IFS= read -r pod; do
    count=$(grep -c "delete pod ${pod} " "${STUB_LOG}")
    [ "${count}" -ge 1 ]
    checked=$((checked + 1))
  done < <(sed -n 's/.* run \(cilium-gw-probe-[^ ]*\) .*/\1/p' "${STUB_LOG}")
  [ "${checked}" -eq 2 ]
  run grep -E ' (create|apply|delete) ' "${STUB_LOG}"
  [ "$(printf '%s\n' "${output}" | grep -vc 'delete pod cilium-gw-probe-')" -eq 0 ]
}

@test "cilium-gateway-api probe: FAIL when a Gateway API CRD is missing" {
  export MISSING_CRDS="grpcroutes.gateway.networking.k8s.io"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: required Gateway API CRD grpcroutes.gateway.networking.k8s.io is missing"* ]]
  [ "$(grep -c ' run ' "${STUB_LOG}")" -eq 0 ]
}

@test "cilium-gateway-api probe: FAIL when CRDs are not the v1.4.1 bundle" {
  export CRD_BUNDLE="v1.7.0"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"bundle-version 'v1.7.0', Cilium 1.19 documents v1.4.1"* ]]
}

@test "cilium-gateway-api probe: FAIL when the CRDs were created after cilium-operator started" {
  export CRD_CREATED="2026-12-26T14:30:00Z"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"after cilium-operator started"* ]]
}

@test "cilium-gateway-api probe: FAIL when no cilium-operator pod exists" {
  export OP_COUNT=0
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: no cilium-operator pod found"* ]]
}

@test "cilium-gateway-api probe: FAIL when GatewayClass cilium does not exist (gatewayAPI disabled)" {
  export GC_MISSING=1
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: GatewayClass cilium controllerName is ''"* ]]
}

@test "cilium-gateway-api probe: FAIL when GatewayClass belongs to another controller" {
  export GC_CONTROLLER="gateway.envoyproxy.io/gatewayclass-controller"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: GatewayClass cilium controllerName"* ]]
}

@test "cilium-gateway-api probe: FAIL when GatewayClass is not Accepted" {
  export GC_ACCEPTED="False"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: GatewayClass cilium Accepted='False'"* ]]
}

@test "cilium-gateway-api probe: FAIL when GatewayClass is not owned by the cilium helm release" {
  export GC_OWNER=""
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"is not owned by the cilium helm release"* ]]
}

@test "cilium-gateway-api probe: FAIL when the Gateway is not Programmed" {
  export GW_PROGRAMMED="False"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: Gateway sample-catalog-api Programmed='False'"* ]]
}

@test "cilium-gateway-api probe: FAIL when the Gateway has no address" {
  export GW_ADDR=""
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"has no IPv4 address in status"* ]]
}

@test "cilium-gateway-api probe: FAIL when a Gateway listener is not Programmed" {
  export LISTENER_PROGRAMMED="False"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"listeners are not all Programmed=True"* ]]
}

@test "cilium-gateway-api probe: FAIL when the HTTPRoute is not Accepted by the Cilium controller" {
  export ROUTE_ACCEPTED="False"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: HTTPRoute sample-catalog-api Accepted='False'"* ]]
}

@test "cilium-gateway-api probe: FAIL when only another controller reports on the HTTPRoute" {
  export ROUTE_CONTROLLER="gateway.nginx.org/nginx-gateway-controller"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Accepted='' from io.cilium/gateway-controller"* ]]
}

@test "cilium-gateway-api probe: FAIL when the Gateway Service is not a LoadBalancer" {
  export SVC_TYPE="ClusterIP"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"type is 'ClusterIP', expected LoadBalancer"* ]]
}

@test "cilium-gateway-api probe: FAIL when the Service ingress IP differs from the Gateway address" {
  export SVC_INGRESS="198.51.100.250"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ingress IP '198.51.100.250' != Gateway address 198.51.100.240"* ]]
}

@test "cilium-gateway-api probe: FAIL when the matching request returns the wrong status" {
  export MATCH_STATUS="503" MATCH_BODY="upstream down"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"matching request returned status '503', expected 200"* ]]
}

@test "cilium-gateway-api probe: FAIL when the matching request returns the wrong body" {
  export MATCH_BODY="catalog-api cilium-l3-proof routed-by=somebody-else"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"matching request body"* ]]
}

@test "cilium-gateway-api probe: FAIL when a non-matching host does not return 404" {
  export NOMATCH_STATUS="200" NOMATCH_BODY="anything"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"non-matching host returned status '200', expected 404"* ]]
}

@test "cilium-gateway-api probe: FAIL when a non-matching host gets the product body" {
  export NOMATCH_STATUS="404" NOMATCH_BODY="catalog-api cilium-l3-proof routed-by=cilium-gateway-api"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"non-matching host response contains the product body"* ]]
}
