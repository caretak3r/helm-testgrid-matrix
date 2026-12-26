#!/usr/bin/env bats
# Run both consumer probes through the engine's smoke-script ABI.
setup() {
  set -o pipefail
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PROJECT_DIR="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT_DIR" ] || PROJECT_DIR="$ENGINE/../../../../examples/sample-product-chart"
  export PROJECT_DIR KUBE_CONTEXT=kind-probe NGF_BACKEND_ATTEMPTS=1
  export CALLS="$BATS_TEST_TMPDIR/calls" STATE="$BATS_TEST_TMPDIR/state"
  export ARTIFACTS_DIR="$BATS_TEST_TMPDIR/artifacts"
  mkdir -p "$ARTIFACTS_DIR" "$BATS_TEST_TMPDIR/bin"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  FIX="$PROJECT_DIR/chart-test/fixtures/gateway-api"
  GRANT="$PROJECT_DIR/chart-test/scenarios/gateway-api/gateway-api-reference-grant.yaml"
  TLS="$PROJECT_DIR/chart-test/scenarios/gateway-api/gateway-api-backend-tls-policy.yaml"

  cat > "$BATS_TEST_TMPDIR/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$CALLS"
[ "$1 $2 $3" = "--context kind-probe -n" ] || exit 90
ns=$4
shift 4
edge=grant-edge
[ "$NAMESPACE" != sample ] || edge=sample
phase=$(cat "$STATE")
case "$*" in
  "wait --for=condition=Programmed gateway/edge "*) [ "$ns" = "$edge" ] ;;
  "get service -l gateway.networking.k8s.io/gateway-name=edge -o json")
    [ "$ns" = "$edge" ] || exit 91
    echo '{"items":[{"metadata":{"name":"edge-nginx"},"spec":{"ports":[{"port":80}]}}]}' ;;
  "get pods -l gateway.networking.k8s.io/gateway-name=edge -o json")
    [ "$ns" = "$edge" ] || exit 91
    n=$(($(cat "$STATE.dp" 2>/dev/null || echo 0) + 1))
    echo "$n" > "$STATE.dp"
    ready=True
    [ "${DP_NOT_READY:-0}" != never ] && [ "$n" -gt "${DP_NOT_READY:-0}" ] || ready=False
    if [ -n "${DP_NONE:-}" ]; then
      echo '{"items":[]}'
    else
      jq -n --arg r "$ready" '{items:[{metadata:{},status:{conditions:[{type:"Ready",status:$r}]}}]}'
    fi ;;
  "get httproute product -o json")
    [ "$ns" = "$edge" ] || exit 91
    resolved=True
    case "$phase" in denied|revoked) resolved=False ;; esac
    jq -n --arg c "${CONTROLLER-gateway.nginx.org/nginx-gateway-controller}" \
      --arg reason "${REASON-RefNotPermitted}" --arg r "${RESOLVED-$resolved}" \
      --arg gw "${PARENT-edge}" --arg a "${ACCEPTED-True}" --argjson gen "${ROUTE_GEN-2}" '
      {metadata:{generation:2},status:{parents:[{controllerName:$c,parentRef:{name:$gw},
        conditions:[{type:"Accepted",status:$a,observedGeneration:2},
          {type:"ResolvedRefs",status:$r,reason:$reason,observedGeneration:$gen}]}]}}' ;;
  "run backend-"*" --command -- sleep "*) echo "$2" > "$STATE.client" ;;
  "wait --for=condition=Ready pod/"*) [ "$3" = "pod/$(cat "$STATE.client")" ] ;;
  "create -f "*/reference-grant.yaml)
    [ -f "$3" ] && [ "$phase:$ns" = denied:sample-grant ] && [ "${FAULT:-}" != collision ] || exit 1
    echo granted > "$STATE" ;;
  "delete referencegrant allow-product"*) echo revoked > "$STATE" ;;
  "exec deployment/sample -c app -- cat /etc/tls/ca.crt")
    printf '%s\n' '-----BEGIN CERTIFICATE-----' 'test-ca' '-----END CERTIFICATE-----' ;;
  "exec deployment/sample -c app -- sh -c "*)
    cd "$BATS_TEST_TMPDIR"
    mkdir -p html
    sh -c "${8//\/usr\/share\/nginx\/html/html}" "${@:9}" ;;
  "create configmap backend-ca --from-literal=ca.crt="*"test-ca"*) touch "$STATE.ca" ;;
  "create -f "*/backend-tls-policy.yaml)
    [ -f "$3" ] && [ -f "$STATE.ca" ] && [ "$ns" = sample ] || exit 1
    echo trusted > "$STATE" ;;
  "patch backendtlspolicy product "*)
    case "$*" in
      *wrong.example.test*) echo mismatch > "$STATE" ;;
      *sample.sample.svc.cluster.local*) echo restored > "$STATE" ;;
      *) exit 1 ;;
    esac ;;
  "get backendtlspolicy product -o json")
    hostname=sample.sample.svc.cluster.local
    [ "$phase" != mismatch ] || hostname=wrong.example.test
    jq -n --arg name "$hostname" --arg a "${POLICY-True}" --arg gw "${ANCESTOR-edge}" \
      --argjson gen "${OBSERVED-3}" '{metadata:{generation:3},spec:{validation:{hostname:$name}},
      status:{ancestors:[{controllerName:"gateway.nginx.org/nginx-gateway-controller",
        ancestorRef:{kind:"Gateway",name:$gw,namespace:"sample"},
        conditions:[{type:"Accepted",status:$a,observedGeneration:$gen}]}]}}' ;;
  "exec backend-"*" -- curl "*)
    client=$(cat "$STATE.client")
    [ "$2" = "$client" ] && [[ "$*" == *"Host: product.example.test"* ]] || exit 92
    [[ "$*" == *" --max-time 8 "* && "$*" == *' -w \n%{http_code} '* ]] || exit 93
    path=api
    [ "$ns" != sample ] || path="$client"
    [ "${!#}" = "http://edge-nginx.$edge.svc/$path" ] || exit 94
    c=$(($(cat "$STATE.conn" 2>/dev/null || echo 0) + 1))
    echo "$c" > "$STATE.conn"
    [ "$c" -gt "${CONNECT_FAILS:-0}" ] || exit 7
    echo "$phase" >> "$STATE.traffic"
    product="catalog-api ok routed-by=grant-edge"
    if [ "$ns" = sample ]; then
      product=$(cat "$BATS_TEST_TMPDIR/html/$client")
    fi
    case "$phase" in
      denied|revoked) code=500; body=denied ;;
      plaintext) code=400; body='The plain HTTP request was sent to HTTPS port' ;;
      mismatch) code=502; body='Bad Gateway' ;;
      granted|trusted|restored) code=200; body="$product" ;;
      *) exit 95 ;;
    esac
    if [ "$phase" = "${BREAK_PHASE:-}" ]; then
      code="${CODE:-$code}"
      body="${BODY:-$product}"
    fi
    printf '%s\n%s' "$body" "$code"
    [ "$phase" != "${CURL_ERROR:-}" ] || exit 28 ;;
  "delete pod "*|"delete backendtlspolicy product"*|"delete configmap backend-ca"*) ;;
  *) echo "unexpected kubectl call $*" >&2; exit 99 ;;
esac
STUB
  printf '#!/bin/sh\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/sleep"
  chmod +x "$BATS_TEST_TMPDIR/bin/"*
}

probe() {
  local scenario=$1
  shift
  export NAMESPACE="$(yq '.product.namespace' "$scenario")"
  export RELEASE="$(yq '.product.release' "$scenario")"
  if [ "$scenario" = "$GRANT" ]; then echo denied > "$STATE"; else echo plaintext > "$STATE"; fi
  : > "$STATE.traffic"
  run env "$@" bash "$ENGINE/asserts/smoke-script.sh" "$scenario" "$(yq '.asserts | length - 1' "$scenario")"
}

reject() {
  probe "$@"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL:"* && "$output" != *"ASSERTION_DEPTH: L3"* ]]
}

@test "Gateway backend scenarios use kind, NGF and executable L3 probes" {
  for s in "$GRANT" "$TLS"; do
    yq -e '.cluster.provider == "kind" and .tier == "live" and .category == "gateway-api" and .asserts[-1].type == "smoke-script"' "$s"
    [ -x "$PROJECT_DIR/$(yq '.asserts[-1].path' "$s")" ]
    yq -e '.cluster.preinstall[0].path | contains("/v1.7.0/standard-install.yaml")' "$s"
    [ "$(yq '.cluster.preinstall[1].version' "$s")" = 2.9.2 ]
    local route=reference-grant-route ns=grant-edge
    if [ "$s" = "$TLS" ]; then route=backend-tls-route; ns=sample; fi
    [ "$(yq '.cluster.preinstall[-1].namespace' "$s")" = "$ns" ]
    [ "$(yq '.cluster.preinstall[-1].path' "$s")" = "chart-test/fixtures/gateway-api/$route.yaml" ]
    yq -o=json "$FIX/$route.yaml" | jq -es '
      .[0].metadata.name=="edge" and .[0].spec.gatewayClassName=="nginx" and
      .[0].spec.listeners[0].protocol=="HTTP" and .[0].spec.listeners[0].port==80 and
      .[1].metadata.name=="product" and .[1].spec.parentRefs==[{name:"edge"}] and
      .[1].spec.hostnames==["product.example.test"]'
    while IFS= read -r file; do
      [ -f "$PROJECT_DIR/$file" ]
    done < <(yq '.cluster.preinstall[] | select(.kind == "raw_manifest") | .path | select(test("^chart-test/"))' "$s")
  done
}

@test "ReferenceGrant allows only the edge HTTPRoutes to use the rendered product Service" {
  yq -o=json "$FIX/reference-grant.yaml" | jq -e '
    .kind=="ReferenceGrant" and .metadata.namespace=="sample-grant" and
    .spec.from==[{group:"gateway.networking.k8s.io",kind:"HTTPRoute",namespace:"grant-edge"}] and
    .spec.to==[{group:"",kind:"Service",name:"sample-catalog-api"}]'
  yq -o=json "$FIX/reference-grant-route.yaml" | jq -es '
    all(.[]; .metadata.namespace=="grant-edge") and .[0].kind=="Gateway" and .[1].kind=="HTTPRoute" and
    .[1].spec.rules[0].backendRefs==[{name:"sample-catalog-api",namespace:"sample-grant",port:80}] and
    .[1].spec.rules[0].filters[0].requestHeaderModifier.set==[{name:"X-Routed-By",value:"grant-edge"}]'
  helm template sample "$PROJECT_DIR/$(yq '.product.chart' "$GRANT")" |
    yq -e 'select(.kind=="Service") | .metadata.name=="sample-catalog-api" and .spec.ports[0].port==80'
}

@test "BackendTLSPolicy targets only the chart HTTPS Service and the issued DNS name" {
  yq -o=json "$FIX/backend-tls-policy.yaml" | jq -e '
    .kind=="BackendTLSPolicy" and .metadata.namespace=="sample" and
    .spec.targetRefs==[{group:"",kind:"Service",name:"sample"}] and
    .spec.validation.caCertificateRefs==[{group:"",kind:"ConfigMap",name:"backend-ca"}] and
    .spec.validation.hostname=="sample.sample.svc.cluster.local"'
  yq -e '.spec.dnsNames | contains(["sample.sample.svc.cluster.local"])' "$PROJECT_DIR/chart-test/fixtures/certificates/leaf-certificate.yaml"
  yq -o=json "$FIX/backend-tls-route.yaml" | jq -es '
    all(.[]; .metadata.namespace=="sample") and .[0].kind=="Gateway" and .[1].kind=="HTTPRoute" and
    .[1].spec.rules[0].backendRefs==[{name:"sample",port:443}]'
  helm template sample "$PROJECT_DIR/$(yq '.product.chart' "$TLS")" -f "$PROJECT_DIR/$(yq '.product.values' "$TLS")" |
    yq -o=json | jq -es '
      any(.[]; .kind=="Service" and .metadata.name=="sample" and [.spec.ports[].port]==[443] and .spec.ports[0].targetPort==443) and
      any(.[]; .kind=="Deployment" and any(.spec.template.spec.volumes[]; .secret.secretName=="sample-tls")) and
      any(.[]; .kind=="ConfigMap" and (.data["default.conf"] | contains("listen 443 ssl;")))'
}

@test "ReferenceGrant requires denial, exact product traffic and denial after revocation" {
  probe "$GRANT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L3"* ]]
  [ "$(cat "$STATE.traffic")" = $'denied\ngranted\nrevoked' ]
  grep -q "delete pod $(cat "$STATE.client")" "$CALLS"
}

@test "ReferenceGrant rejects unrelated refusals, stale access and incorrect parents" {
  for bad in REASON=BackendNotFound RESOLVED=True ACCEPTED=False PARENT=other CONTROLLER=other ROUTE_GEN=1; do
    reject "$GRANT" "$bad"
    [ ! -s "$STATE.traffic" ]
  done
  run grep -q 'create -f ' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "ReferenceGrant rejects bypass, wrong status, leaked bodies, wrong product and failed curl" {
  reject "$GRANT" BREAK_PHASE=denied CODE=200
  reject "$GRANT" BREAK_PHASE=denied CODE=404 BODY=missing
  reject "$GRANT" BREAK_PHASE=denied
  reject "$GRANT" BREAK_PHASE=granted BODY=other
  grep -q 'delete referencegrant allow-product' "$CALLS"
  reject "$GRANT" CURL_ERROR=granted
  reject "$GRANT" BREAK_PHASE=revoked CODE=200
}

@test "Data plane pod not Ready at first: the probe polls until Ready, then passes" {
  probe "$GRANT" DP_NOT_READY=2
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS: data plane for Gateway edge is Ready"* ]]
  [ "$(cat "$STATE.dp")" = 3 ]
}

@test "Data plane pod never Ready: the probe fails at the bound with a clear message" {
  ulimit -t 20
  reject "$GRANT" DP_NOT_READY=never NGF_DATAPLANE_ATTEMPTS=3
  [[ "$output" == *"data plane for Gateway edge not Ready after 3 polls"* ]]
  [ "$(cat "$STATE.dp")" = 3 ]
  [ ! -s "$STATE.traffic" ]
}

@test "No data plane pod found: the probe falls through to the request retry" {
  probe "$GRANT" DP_NONE=1 NGF_DATAPLANE_FIND_ATTEMPTS=2 CONNECT_FAILS=1
  [ "$status" -eq 0 ]
  [[ "$output" == *"NOTE: no data-plane pod for Gateway edge"* ]]
  [ "$(cat "$STATE.dp")" = 2 ]
  [ "$(cat "$STATE.conn")" = 4 ]
}

@test "First request retries connect errors and passes when the data plane answers" {
  probe "$GRANT" CONNECT_FAILS=2
  [ "$status" -eq 0 ]
  [ "$(cat "$STATE.traffic")" = $'denied\ngranted\nrevoked' ]
  [ "$(cat "$STATE.conn")" = 5 ]
}

@test "Connect errors that never clear fail at the bound" {
  ulimit -t 20
  reject "$GRANT" CONNECT_FAILS=99 NGF_CONNECT_ATTEMPTS=3
  [[ "$output" == *"denied request failed (curl exit 7)"* ]]
  [ "$(cat "$STATE.conn")" = 3 ]
}

@test "A real HTTP status is not retried as a connect error" {
  reject "$GRANT" BREAK_PHASE=denied CODE=404 BODY=missing NGF_CONNECT_ATTEMPTS=5
  [ "$(cat "$STATE.conn")" = 1 ]
}

@test "ReferenceGrant never removes a pre-existing grant" {
  reject "$GRANT" FAULT=collision
  [ "$(cat "$STATE.traffic")" = denied ]
  run grep -q 'delete referencegrant' "$CALLS"
  [ "$status" -eq 1 ]
}

@test "BackendTLSPolicy proves plaintext failure, TLS success, SAN rejection and recovery" {
  probe "$TLS"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L3"* ]]
  [ "$(cat "$STATE.traffic")" = $'plaintext\ntrusted\nmismatch\nrestored' ]
  grep -q 'delete backendtlspolicy product' "$CALLS"
  grep -q 'delete configmap backend-ca' "$CALLS"
  grep -q "delete pod $(cat "$STATE.client")" "$CALLS"
  run grep -Eq 'get secret|tls.key' "$CALLS"
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/html")" ]
}

@test "BackendTLSPolicy rejects stale status, wrong ancestors and unaccepted policies" {
  for bad in POLICY=False OBSERVED=2 ANCESTOR=wrong; do
    reject "$TLS" "$bad"
    [ "$(cat "$STATE.traffic")" = plaintext ]
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/html")" ]
  done
}

@test "BackendTLSPolicy cannot pass on Accepted alone, generic errors or plaintext fallback" {
  reject "$TLS" BREAK_PHASE=plaintext CODE=200
  reject "$TLS" BREAK_PHASE=plaintext BODY=unrelated
  reject "$TLS" BREAK_PHASE=trusted BODY=stale
  reject "$TLS" BREAK_PHASE=trusted CODE=502 BODY=failed
  reject "$TLS" BREAK_PHASE=mismatch CODE=200
  reject "$TLS" BREAK_PHASE=mismatch CODE=503 BODY=unavailable
  reject "$TLS" CURL_ERROR=mismatch
  reject "$TLS" BREAK_PHASE=restored CODE=502 BODY=failed
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/html")" ]
}
