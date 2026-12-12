#!/usr/bin/env bats
# Hermetic tests for the NGINX Gateway Fabric live probe. kubectl and sleep
# are stubbed; each test drives the stub with env vars that describe the
# cluster evidence and asserts the probe PASSes or FAILs on it.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/nginx-gateway-fabric-live.sh"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  STUB_LOG="${WORK_DIR}/kubectl.log"
  POD_DIR="${WORK_DIR}/pods"
  mkdir -p "${STUB_DIR}" "${POD_DIR}" "${WORK_DIR}/artifacts"
  : > "${STUB_LOG}"
  export STUB_LOG POD_DIR
  export PATH="${STUB_DIR}:${PATH}"
  export ARTIFACTS_DIR="${WORK_DIR}/artifacts"
  export REPORT_DIR="${WORK_DIR}"
  export NAMESPACE=sample RELEASE=sample KUBE_CONTEXT=kind-helm-testgrid-matrix-gateway-test
  export NGF_PROBE_WAIT_ATTEMPTS=1 NGF_PROBE_WAIT_SLEEP=0 NGF_PROBE_REQUEST_ATTEMPTS=2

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

case "${verb} ${kind}" in
  "get crd")
    case " ${MISSING_CRDS:-} " in *" ${name} "*) exit 1 ;; esac
    jq -n --arg n "${name}" --arg b "${CRD_BUNDLE-v1.7.0}" \
      '{metadata:{name:$n,annotations:{"gateway.networking.k8s.io/bundle-version":$b,"gateway.networking.k8s.io/channel":"standard"}}}'
    ;;
  "get gatewayclass")
    jq -n --arg c "${GC_CONTROLLER-gateway.nginx.org/nginx-gateway-controller}" --arg a "${GC_ACCEPTED-True}" \
      '{spec:{controllerName:$c},status:{conditions:[{type:"Accepted",status:$a}]}}'
    ;;
  "get httproute")
    if [ "${name}" = "-l" ]; then
      [ "${ROUTE_COUNT-1}" = "0" ] && { echo '{"items":[]}'; exit 0; }
      jq -n --arg g "${gw}" --arg h "${ROUTE_HOSTNAME-catalog.ngf.example.test}" \
        '{items:[{metadata:{name:$g},spec:{parentRefs:[{name:$g,sectionName:"http"}],hostnames:[$h],
          rules:[{matches:[{path:{type:"PathPrefix",value:"/api"}}]}]}}]}'
    else
      jq -n --arg g "${gw}" --arg c "${ROUTE_CONTROLLER-gateway.nginx.org/nginx-gateway-controller}" \
        --arg a "${ROUTE_ACCEPTED-True}" --arg r "${ROUTE_RESOLVED-True}" \
        '{status:{parents:[{controllerName:$c,parentRef:{name:$g},
          conditions:[{type:"Accepted",status:$a},{type:"ResolvedRefs",status:$r}]}]}}'
    fi
    ;;
  "get gateway")
    jq -n --arg p "${GW_PROGRAMMED-True}" --arg lp "${LISTENER_PROGRAMMED-True}" \
      '{spec:{gatewayClassName:"nginx"},status:{conditions:[{type:"Programmed",status:$p}],
        listeners:[{name:"http",conditions:[{type:"Programmed",status:$lp}]}]}}'
    ;;
  "get service")
    [ "${SVC_COUNT-1}" = "0" ] && { echo '{"items":[]}'; exit 0; }
    jq -n --arg v "${SVC_INFRA_LABEL-catalog-api}" \
      '{items:[{metadata:{name:"sample-catalog-api-nginx",labels:{"app.kubernetes.io/part-of":$v,
        "gateway.networking.k8s.io/gateway-name":"sample-catalog-api"}},
        spec:{clusterIP:"10.96.10.20",ports:[{name:"port-80",port:80}]}}]}'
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
  "get pod")
    printf '%s' "${POD_PHASE-Succeeded}"
    ;;
  "logs "*)
    host=$(cat "${POD_DIR}/${kind}")
    if [ "${host}" = "catalog.ngf.example.test" ]; then
      printf '%s\n\nHTTP_STATUS:%s\n' "${MATCH_BODY-catalog-api ngf-l3-proof routed-by=nginx-gateway-fabric}" "${MATCH_STATUS-200}"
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

@test "nginx-gateway-fabric probe: PASS on correct NGF evidence and writes artifacts" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: HTTP 200 body='catalog-api ngf-l3-proof routed-by=nginx-gateway-fabric'"* ]]
  [[ "${output}" == *"PASS: non-matching host returned 404"* ]]
  [ -s "${ARTIFACTS_DIR}/nginx-gateway-fabric/response-match.txt" ]
  [ -s "${ARTIFACTS_DIR}/nginx-gateway-fabric/response-nomatch.txt" ]
  [ -s "${ARTIFACTS_DIR}/nginx-gateway-fabric/gateway.json" ]
}

@test "nginx-gateway-fabric probe: only creates uniquely named pods and deletes each one" {
  run bash "${PROBE}"
  [ "${status}" -eq 0 ]
  created=$(grep -c ' run ngf-probe-[0-9a-f]\{8\}-' "${STUB_LOG}")
  [ "${created}" -eq 2 ]
  checked=0
  while IFS= read -r pod; do
    count=$(grep -c "delete pod ${pod} " "${STUB_LOG}")
    [ "${count}" -ge 1 ]
    checked=$((checked + 1))
  done < <(sed -n 's/.* run \(ngf-probe-[^ ]*\) .*/\1/p' "${STUB_LOG}")
  [ "${checked}" -eq 2 ]
  run grep -E ' (create|apply|delete) ' "${STUB_LOG}"
  [ "$(printf '%s\n' "${output}" | grep -vc 'delete pod ngf-probe-')" -eq 0 ]
}

@test "nginx-gateway-fabric probe: FAIL when a Gateway API CRD is missing" {
  export MISSING_CRDS="httproutes.gateway.networking.k8s.io"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: required Gateway API CRD httproutes.gateway.networking.k8s.io is missing"* ]]
  [ "$(grep -c ' run ' "${STUB_LOG}")" -eq 0 ]
}

@test "nginx-gateway-fabric probe: FAIL when CRDs are not the v1.7.0 bundle" {
  export CRD_BUNDLE="v1.1.0"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"bundle-version 'v1.1.0', NGF 2.9.2 requires v1.7.0"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when GatewayClass belongs to another controller" {
  export GC_CONTROLLER="gateway.envoyproxy.io/gatewayclass-controller"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: GatewayClass nginx controllerName"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when the Gateway is not Programmed" {
  export GW_PROGRAMMED="False"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Programmed='False'"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when the HTTPRoute is not Accepted by NGF" {
  export ROUTE_ACCEPTED="False"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Accepted='False'"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when the HTTPRoute status comes from another controller" {
  export ROUTE_CONTROLLER="example.com/other-controller"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"FAIL: HTTPRoute sample-catalog-api Accepted=''"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when the release has no HTTPRoute" {
  export ROUTE_COUNT=0
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"expected exactly 1 HTTPRoute for release sample, found 0"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when NGF provisioned no data-plane Service" {
  export SVC_COUNT=0
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"found 0"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when Gateway infrastructure labels did not propagate" {
  export SVC_INFRA_LABEL=""
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"label app.kubernetes.io/part-of=''"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when the matching request returns a non-product status" {
  export MATCH_STATUS=503
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"matching request returned status '503', expected 200"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when the body lacks the HTTPRoute filter header (gateway bypassed)" {
  export MATCH_BODY="catalog-api ngf-l3-proof routed-by="
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"matching request body"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when a non-matching host is served (catch-all route)" {
  export NOMATCH_STATUS=200
  export NOMATCH_BODY="catalog-api ngf-l3-proof routed-by=nginx-gateway-fabric"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"non-matching host returned status '200', expected 404"* ]]
}

@test "nginx-gateway-fabric probe: FAIL when the probe pod fails" {
  export POD_PHASE=Failed
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
}

@test "nginx-gateway-fabric probe: FAIL without an ARTIFACTS_DIR" {
  export ARTIFACTS_DIR="${WORK_DIR}/does-not-exist"
  run bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ARTIFACTS_DIR must point"* ]]
  [ "$(wc -l < "${STUB_LOG}")" -eq 0 ]
}
