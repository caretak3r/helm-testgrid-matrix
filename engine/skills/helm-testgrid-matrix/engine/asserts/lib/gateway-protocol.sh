#!/usr/bin/env bash
# Shared control-plane checks for the three protocol probes. Resolve the Service
# from the Gateway, never from the backend or a pending LoadBalancer address.
# shellcheck source-path=SCRIPTDIR source=./assert-helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/assert-helpers.sh"

route_fail() {
  echo "ASSERTION_RESULT: FAIL"
  jq -nr --arg reason "$1" '"ASSERTION_DETAIL: " + ({reason:$reason} | tojson)'
  exit 1
}

route_ctl() { kubectl --context "$KUBE_CONTEXT" "$@"; }

route_client() {
  route_ctl -n "$ns" run "ct-$kind-$$-$RANDOM" --rm -i --quiet --restart=Never \
    --pod-running-timeout=60s --image="$1" "${@:2}"
}

route_attempt() {
  local gateway_json class controller selector proxy
  reason="listener $gateway/$listener is not programmed for $protocol"
  gateway_json=$(route_ctl -n "$ns" get gateway.gateway.networking.k8s.io "$gateway" -o json) || return 1
  class=$(jq -er '.spec.gatewayClassName | select(test("^[a-z0-9][a-z0-9.-]*$"))' <<< "$gateway_json") || return 1
  port=$(jq -er --arg name "$listener" --arg protocol "$protocol" '
    .metadata.generation as $gen | select($gen > 0) |
    select(any(.status.listeners[]?; .name == $name and any(.conditions[]?;
      .type == "Programmed" and .status == "True" and .observedGeneration == $gen))) |
    .spec.listeners[] | select(.name == $name and .protocol == $protocol and
      ($protocol != "TLS" or .tls.mode == "Passthrough")) | .port | numbers
  ' <<< "$gateway_json") || return 1

  reason="GatewayClass $class is not accepted"
  controller=$(route_ctl get gatewayclass.gateway.networking.k8s.io "$class" -o json |
    jq -er '.metadata.generation as $gen | select($gen > 0 and any(.status.conditions[]?;
      .type=="Accepted" and .status=="True" and .observedGeneration==$gen)) |
      .spec.controllerName | strings | select(length>0)') || return 1

  # Conditions on other parents or from earlier generations are not evidence.
  reason="$kind $route lacks current acceptance or resolved references to $backend on $gateway/$listener"
  backend_port=$(route_ctl -n "$ns" get "$kind.gateway.networking.k8s.io" "$route" -o json |
    jq -er --arg gw "$gateway" --arg ns "$ns" --arg section "$listener" --arg c "$controller" \
      --arg backend "$backend" --arg host "$host" --argjson port "$port" '
      .metadata.generation as $gen |
      def ready($t): any(.conditions[]?; .type==$t and .status=="True" and .observedGeneration==$gen);
      def parent: .name==$gw and (.namespace // $ns)==$ns and .sectionName==$section and (.port // $port)==$port and
        (.kind // "Gateway")=="Gateway" and (.group // "gateway.networking.k8s.io")=="gateway.networking.k8s.io";
      select($gen>0 and any(.spec.parentRefs[]?; parent) and
        any(.status.parents[]?; .controllerName==$c and (.parentRef | parent) and
          ready("Accepted") and ready("ResolvedRefs"))) |
      select($host=="" or any(.spec.hostnames[]?; .==$host)) |
      [.spec.rules[]?.backendRefs[]?] | select(length==1) | .[0] |
      select(.name==$backend and (.namespace // $ns)==$ns and
        (.kind // "Service")=="Service" and (.group // "")=="" and (.weight // 1)>0) | .port | numbers
    ') || return 1

  reason="expected one proxy Service for $ns/$gateway on port $port"
  if [[ "$controller" == gateway.envoyproxy.io/gatewayclass-controller ]]; then
    selector="gateway.envoyproxy.io/owning-gateway-name=$gateway,gateway.envoyproxy.io/owning-gateway-namespace=$ns"
  else
    [[ "$controller_ns" == "$ns" ]] || return 1
    selector="gateway.networking.k8s.io/gateway-name=$gateway"
  fi
  proxy=$(route_ctl -n "$controller_ns" get svc -l "$selector" -o json |
    jq -er --argjson port "$port" '
      [.items[] | select(any(.spec.ports[]?; .port==$port and (.protocol // "TCP")=="TCP"))] |
      select(length==1) | .[0].metadata.name | select(test("^[a-z0-9][a-z0-9-]*$"))
    ') || return 1
  [[ "$proxy.$controller_ns" != "$backend.$ns" ]] || return 1
  service="$proxy.$controller_ns.svc"
  reason="$kind traffic check failed through $service:$port"
  # The protocol callback gets the proxy endpoint, requested hostname, expected
  # service or prefix, and the direct endpoint for the TLS comparison.
  route_probe "$service" "$port" "$host" "$expected" "$backend.$ns.svc" "$backend_port"
}

route_main() {
  local kind=$1 protocol=$2 scenario=$3 index=$4 fields retries seconds reason="timeout before first probe"
  local ns gateway listener route controller_ns backend host expected port service backend_port
  [[ -n ${KUBE_CONTEXT:-} && $index =~ ^[0-9]+$ ]] || route_fail "test context and numeric assertion index required"
  fields=$(yq -o=json ".asserts[$index]" "$scenario" | jq -er --arg kind "$kind" '
    [.namespace,.gateway_name,.listener,.route_name,.controller_namespace,.backend_service] as $names |
    select(all($names[]; test("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$"))) |
    (.retries // 0) as $retries | select($retries|tostring|test("^[0-9]+$")) |
    ((.timeout // "5m") | capture("^(?<n>[1-9][0-9]*)(?<unit>[smh]?)$") |
      (.n|tonumber) * ({"":1,s:1,m:60,h:3600}[.unit])) as $seconds |
    (if $kind=="tcproute" then ["-",(.response_prefix|select(test("^[A-Za-z0-9_.:-]+$")))]
     else [(.gateway_host|select(test("^[a-z0-9][-a-z0-9.]*$"))),
       (if $kind=="grpcroute" then .expected_service|select(test("^[A-Za-z_][A-Za-z0-9_.]*$")) else "-" end)]
     end) as $probe | select($probe|length==2) |
    $names + $probe + [$retries,$seconds] | @tsv
  ') || route_fail "invalid $kind assertion settings"
  IFS=$'\t' read -r ns gateway listener route controller_ns backend host expected retries seconds <<< "$fields"
  if [[ $kind == tcproute ]]; then host=""; fi
  wait_with_backoff "$retries" "$seconds" -- route_attempt || route_fail "$reason"
  echo "ASSERTION_RESULT: PASS"
  jq -nr --arg gateway "$gateway" --arg route "$route" --arg namespace "$ns" --arg listener "$listener" \
    --arg service "$service" --arg backend "$backend" --argjson port "$port" \
    '"ASSERTION_DETAIL: " + ({$gateway,$route,$namespace,$listener,$service,$backend,$port} | tojson)'
}
