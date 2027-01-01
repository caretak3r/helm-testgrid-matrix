#!/usr/bin/env bats
# Load real Gateway and Route specs. Stub status and run the client commands locally.
setup() {
  set -o pipefail
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PROJECT="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT" ] || PROJECT="$ENGINE/../../../../examples/sample-product-chart"
  PREFIX="$PROJECT/chart-test/scenarios/gateway-api/gateway-api-envoy-gateway"
  FIX="$PROJECT/chart-test/fixtures/gateway-api"
  export D="$BATS_TEST_TMPDIR" KUBE_CONTEXT=kind-protocols WAIT_BACKOFF_SLEEP_CMD=true
  export PATH="$D:$PATH"
  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$D/log"
[ "$1 $2" = '--context kind-protocols' ]
shift 2
case "$*" in
  "get gatewayclass.gateway.networking.k8s.io envoy -o json")
    jq -n --arg a "${CLASS_STATUS-True}" '{metadata:{generation:1},
      spec:{controllerName:"gateway.envoyproxy.io/gatewayclass-controller"},
      status:{conditions:[{type:"Accepted",status:$a,observedGeneration:1}]}}' ;;
  "-n sample get gateway.gateway.networking.k8s.io $GW -o json")
    jq --arg prog "${PROGRAMMED-True}" --arg mode "${MODE:-}" '
      .metadata.generation=2 |
      (if $mode!="" then .spec.listeners[0].tls.mode=$mode else . end) |
      .status.listeners=[{name:"other",conditions:[{type:"Programmed",status:"True",observedGeneration:2}]},
        {name:.spec.listeners[0].name,conditions:[{type:"Programmed",status:$prog,observedGeneration:2}]}]
    ' "$D/gateway" ;;
  "-n sample get $KIND.gateway.networking.k8s.io $ROUTE -o json")
    [ "${FAULT:-}" != missing ] || exit 1
    jq --arg fault "${FAULT:-}" '
      .metadata.generation=3 | .spec.parentRefs[0] as $ref |
      {parentRef:$ref,controllerName:"gateway.envoyproxy.io/gatewayclass-controller",
        conditions:[{type:"Accepted",status:"True",observedGeneration:3},
          {type:"ResolvedRefs",status:"True",observedGeneration:3}]} as $ok |
      .status.parents=[($ok | .parentRef.name="other"), $ok] |
      if $fault=="stale" then .status.parents[1].conditions[0].observedGeneration=2
      elif $fault=="rejected" then .status.parents[1].conditions[0].status="False"
      elif $fault=="unresolved" then .status.parents[1].conditions[1].status="False"
      elif $fault=="controller" then .status.parents[1].controllerName="foreign"
      elif $fault=="section" then .status.parents[1].parentRef.sectionName="elsewhere"
      elif $fault=="parentport" then .status.parents[1].parentRef.port=555
      elif $fault=="namespace" then .status.parents[1].parentRef.namespace="foreign"
      elif $fault=="backend" then .spec.rules[0].backendRefs[0].name="other"
      elif $fault=="host" then .spec.hostnames=["other.test"]
      else . end' "$D/route" ;;
  "-n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=$GW,gateway.envoyproxy.io/owning-gateway-namespace=sample -o json")
    jq -n --arg fault "${FAULT:-}" --argjson port "$PORT" '
      {metadata:{name:"proxy"},spec:{ports:[{port:$port}]}} as $svc |
      {items: (if $fault=="ambiguous" then [$svc,$svc]
        elif $fault=="port" then [($svc | .spec.ports[0].port=123)]
        else [$svc] end)}' ;;
  "-n sample run "*)
    [[ "$*" == *" --rm "* && "$*" == *" --restart=Never "* ]]
    while [ "$1" != -- ]; do shift; done
    shift
    echo "$*" >> "$D/probes"
    if [ "${FAULT:-}" = transient ] && [ "$(wc -l < "$D/probes")" -eq 1 ]; then exit 1; fi
    if [ "$KIND" = grpcroute ]; then
      [[ "$*" == *"-plaintext "* && "$*" == *"-authority grpc-backend.sample.svc.cluster.local "* ]]
      [[ "$*" == *"proxy.envoy-gateway-system.svc:80 list" ]]
      printf '%s\n' grpc.reflection.v1alpha.ServerReflection "${GRPC_SERVICE-grpcbin.GRPCBin}"
    else
      "$@"
    fi
    exit "${PROBE_RC:-0}" ;;
  *) exit 97 ;;
esac
STUB
  cat > "$D/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$D/requests"
[[ "$*" == *"--max-time "* && "$*" == *"%{certs}"* ]]
case "$*" in
  *"::sample.sample.svc:443 "*"https://sample.sample.svc/") ;;
  *"::proxy.envoy-gateway-system.svc:443 "*"https://sample.sample.svc/")
    [ "${FAULT:-}" != http ] || code=503
    [ "${FAULT:-}" != cert ] || leaf=proxy ;;
  *"::proxy.envoy-gateway-system.svc:443 "*"https://unmatched.invalid/")
    case "${FAULT:-}" in leak) ;; timeout) exit 28 ;; *) exit 35 ;; esac ;;
  *) exit 96 ;;
esac
echo "${code:-200}"
[ "${FAULT:-}" = empty ] || printf 'Cert:-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n' "${leaf:-product}"
STUB
  cat > "$D/nc" <<'STUB'
#!/usr/bin/env bash
set -eu
[ "$*" = "-w 8 proxy.envoy-gateway-system.svc 9000" ]
IFS= read -r line
echo "$line" >> "$D/requests"
case "${FAULT:-}" in
  empty) exit 0 ;;
  stale) echo 'echo:stale' ;;
  wrong) echo "other:$line" ;;
  *) printf '%s\n' "$line" | sh "$D/reply" ;;
esac
STUB
  # The client image supplies BusyBox timeout. Only run the stubbed nc here.
  cat > "$D/timeout" <<'STUB'
#!/bin/sh
[ "$1" = 10 ] || exit 1
shift
exec "$@"
STUB
  chmod +x "$D/kubectl" "$D/curl" "$D/nc" "$D/timeout"
}

load_route() {
  local scenario="$PREFIX-$1.yaml" fixture="$FIX/envoy-gateway-$1-gateway.yaml"
  export KIND=$1
  yq -o=json 'select(.kind=="Gateway")' "$fixture" > "$D/gateway"
  yq -o=json 'select(.kind=="GRPCRoute" or .kind=="TLSRoute" or .kind=="TCPRoute")' "$fixture" > "$D/route"
  GW=$(jq -er .metadata.name "$D/gateway")
  PORT=$(jq -er '.spec.listeners[0].port' "$D/gateway")
  ROUTE=$(jq -er .metadata.name "$D/route")
  export GW PORT ROUTE
  [ "$(jq -r '.kind|ascii_downcase' "$D/route")" = "$KIND" ]
  if [ "$KIND" = tcproute ]; then
    # Exercise the actual response logic from the fixture without a listener.
    yq 'select(.kind=="Deployment") | .spec.template.spec.containers[0].args[0]' \
      "$FIX/envoy-gateway-tcproute-backend.yaml" | sed -n '/^#!\/bin\/sh$/,/^SH$/{ /^SH$/!p; }' > "$D/reply"
    [ -s "$D/reply" ]
  fi
  yq '.asserts = [.asserts[0], .asserts[-1]] | .asserts[1].retries=0' "$scenario" > "$D/input.yaml"
  ASSERT="$ENGINE/asserts/$(yq '.asserts[1].type' "$D/input.yaml").sh"
}

probe() {
  run env "$@" "$ASSERT" "$D/input.yaml" 1
}

expect_pass() {
  probe "$@"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  sed -n 's/^ASSERTION_DETAIL: //p' <<< "$output" |
    jq -e --arg route "$ROUTE" --arg gw "$GW" --argjson port "$PORT" \
      '.route==$route and .gateway==$gw and .port==$port and .service=="proxy.envoy-gateway-system.svc"'
}

expect_fail() {
  probe "$@"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* && "$output" != *"ASSERTION_RESULT: PASS"* ]]
  sed -n 's/^ASSERTION_DETAIL: //p' <<< "$output" | jq -e '.reason | length>0'
}

@test "all three protocol assertions are executable and registered at L3" {
  local type
  for type in grpc-routes-traffic tls-passthrough-routes-traffic tcp-routes-traffic; do
    [ -x "$ENGINE/asserts/$type.sh" ]
    grep -Fxq '# DEPTH: L3' "$ENGINE/asserts/$type.sh"
    [ "$(yq ".[\"$type\"]" "$ENGINE/asserts/registry.yaml")" = L3 ]
  done
}

@test "GRPCRoute requires the exact reflected service and successful grpcurl exit" {
  load_route grpcroute
  expect_pass
  grep -Fq -- '--image=fullstorydev/grpcurl:v1.9.1' "$D/log"
  expect_fail GRPC_SERVICE=grpcbin.GRPCBinOther
  expect_fail GRPC_SERVICE=
  expect_fail PROBE_RC=1
}

@test "TLSRoute checks the backend leaf, HTTPS response and unmatched SNI" {
  load_route tlsroute
  expect_pass
  [ "$(wc -l < "$D/requests")" -eq 3 ]
  local fault
  for fault in cert empty http leak timeout; do expect_fail FAULT="$fault"; done
  expect_fail PROBE_RC=1
}

@test "TLSRoute requires passthrough mode and the configured hostname before traffic" {
  load_route tlsroute
  expect_fail MODE=Terminate
  expect_fail FAULT=host
  [ ! -e "$D/probes" ]
}

@test "TCPRoute requires a fresh echo response from the correct backend" {
  load_route tcproute
  expect_pass
  expect_pass
  [ "$(sort -u "$D/requests" | wc -l)" -eq 2 ]
  expect_fail FAULT=empty
  expect_fail FAULT=stale
  expect_fail FAULT=wrong
  expect_fail PROBE_RC=1
}

@test "a different Accepted parent cannot mask stale, denied or unresolved status" {
  load_route grpcroute
  local fault
  for fault in missing stale rejected unresolved controller section parentport namespace backend host; do
    expect_fail FAULT="$fault"
  done
  [ ! -e "$D/probes" ]
}

@test "the selected listener, GatewayClass and unique proxy Service must be ready" {
  load_route tcproute
  expect_fail CLASS_STATUS=False
  expect_fail PROGRAMMED=False
  expect_fail FAULT=ambiguous
  expect_fail FAULT=port
  [ ! -e "$D/probes" ]
}

@test "a failed probe retries only within the configured budget" {
  load_route grpcroute
  expect_fail FAULT=transient
  [ "$(wc -l < "$D/probes")" -eq 1 ]
  : > "$D/probes"
  yq -i '.asserts[1].retries=1' "$D/input.yaml"
  expect_pass FAULT=transient
  [ "$(wc -l < "$D/probes")" -eq 2 ]
  : > "$D/probes"
  yq -i '.asserts[1].timeout="1s"' "$D/input.yaml"
  expect_fail FAULT=transient
  [ "$(wc -l < "$D/probes")" -eq 1 ]
}

@test "all three route assertions reject an unset KUBE_CONTEXT before calling kubectl" {
  local kind
  unset KUBE_CONTEXT
  for kind in grpcroute tlsroute tcproute; do
    load_route "$kind"
    expect_fail
    [[ "$output" == *"set KUBE_CONTEXT to the test cluster"* ]]
    [ ! -s "$D/log" ]
  done
}

@test "no cluster call without an explicit context and valid route settings" {
  load_route grpcroute
  expect_fail KUBE_CONTEXT=
  yq -i '.asserts[1].route_name="--context=other"' "$D/input.yaml"
  expect_fail
  [ ! -e "$D/log" ]
}

@test "nightly kind fixtures wire each listener to the intended backend port" {
  local kind scenario manifest backend service_port
  for kind in tlsroute tcproute; do
    load_route "$kind"
    scenario="$PREFIX-$kind.yaml"
    yq -o=json "$scenario" | jq -e --arg kind "$kind" '
      .cluster.provider=="kind" and .tier=="live" and .tags==["nightly"] and
      ([.cluster.preinstall[] | select(.kind=="raw_manifest" and (.path | test("^https?://")))] | length)==0 and
      (.labels.unsupported_under_profile // null)==null and
      .cluster.preinstall[0].chart=="oci://docker.io/envoyproxy/gateway-helm" and
      .cluster.preinstall[0].version=="v1.3.0" and
      .cluster.preinstall[-1].path==("chart-test/fixtures/gateway-api/envoy-gateway-"+$kind+"-gateway.yaml")'
    while read -r manifest; do
      [ -f "$PROJECT/$manifest" ]
    done < <(yq '.cluster.preinstall[] | select(.kind=="raw_manifest") | .path | select(test("^chart-test/"))' "$scenario")
    jq -e '.apiVersion=="gateway.networking.k8s.io/v1alpha2"' "$D/route"
    backend=$(jq -r '.spec.rules[0].backendRefs[0].name' "$D/route")
    service_port=$(jq -r '.spec.rules[0].backendRefs[0].port' "$D/route")
    if [ "$kind" = tlsroute ]; then
      helm template sample "$PROJECT/chart" -n sample -f "$PROJECT/$(yq '.product.values' "$scenario")" > "$D/backend"
      grep -q 'listen 443 ssl;' "$D/backend"
    else
      [ "$(yq '.cluster.preinstall[-2].path' "$scenario")" = chart-test/fixtures/gateway-api/envoy-gateway-tcproute-backend.yaml ]
      cp -f "$FIX/envoy-gateway-tcproute-backend.yaml" "$D/backend"
    fi
    yq -o=json 'select(.kind=="Service")' "$D/backend" | jq -e --arg name "$backend" --argjson port "$service_port" \
      '.metadata.name==$name and (.spec.ports|length)==1 and .spec.ports[0].port==$port'
  done
}

@test "route schema rejects missing, protocol-specific and unknown fields" {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema unavailable"
  local schema="$ENGINE/templates/scenario.schema.json" kind
  for kind in grpcroute tlsroute tcproute; do
    load_route "$kind"
    check-jsonschema --schemafile "$schema" "$PREFIX-$kind.yaml"
    yq 'del(.asserts[1].listener)' "$D/input.yaml" > "$D/bad.yaml"
    run check-jsonschema --schemafile "$schema" "$D/bad.yaml"
    [ "$status" -eq 1 ]
    case "$kind" in
      grpcroute) expr='del(.expected_service)' ;;
      tlsroute) expr='del(.gateway_host)' ;;
      tcproute) expr='.gateway_host="wrong"' ;;
    esac
    yq ".asserts[1] |= ($expr)" "$D/input.yaml" > "$D/bad.yaml"
    run check-jsonschema --schemafile "$schema" "$D/bad.yaml"
    [ "$status" -eq 1 ]
    yq '.asserts[1].typo="oops"' "$D/input.yaml" > "$D/bad.yaml"
    run check-jsonschema --schemafile "$schema" "$D/bad.yaml"
    [ "$status" -eq 1 ]
  done
}
