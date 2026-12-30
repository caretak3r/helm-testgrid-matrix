#!/usr/bin/env bats
# The kubectl stub plays the API server: one ServiceMonitor, a Service list that
# only answers the selector `app=web`, the Prometheus resource that selects
# ServiceMonitors with `release=kps`, and the Prometheus targets API. CASE picks the
# failure to inject. A target counts only when it matches the current ServiceMonitor
# spec, so `tgt` builds targets with the discovered labels Prometheus gives.
setup() {
  ASSERTS="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export D="$BATS_TEST_TMPDIR" KUBE_CONTEXT=kind-isolated NAMESPACE=test
  export PATH="$D:$PATH"
  cat > "$D/scenario.yaml" <<'YAML'
id: sm
cluster:
  provider: kind
product:
  chart: chart/
  release: shop
  namespace: test
asserts:
  - type: pods-ready
    namespace: test
  - type: servicemonitor-scraped
    namespace: test
    servicemonitor: web
    prometheus_namespace: monitoring
    prometheus_service: kps-prometheus
    timeout: 1
YAML
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"namespaceSelector":{"matchNames":["test"]},
    "endpoints":[{"port":"metrics","path":"/metrics"}]}}' > "$D/sm.json"
  echo '{"items":[{"metadata":{"name":"web","namespace":"test"},"spec":{"ports":[{"name":"http"},{"name":"metrics"}]}}]}' > "$D/svc.json"
  echo '{"spec":{"selector":{"operator.prometheus.io/name":"kps"}}}' > "$D/psvc.json"
  echo '{"spec":{"serviceMonitorSelector":{"matchLabels":{"release":"kps"}},"serviceMonitorNamespaceSelector":{}}}' > "$D/prom.json"
  echo 'servicemonitor.monitoring.coreos.com/web' > "$D/selected"
  echo 'namespace/test' > "$D/nslist"
  set_targets "$(tgt serviceMonitor/test/web/0 up)" "$(tgt serviceMonitor/monitoring/kps-operator/0 down '{"__meta_kubernetes_namespace":"monitoring"}')"

  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$D/log"
[[ "$1 $2 $3" == "--context kind-isolated --request-timeout=15s" ]] || exit 10
shift 3
case "$*" in
  '-n test get servicemonitors.monitoring.coreos.com web -o json')
    [[ ${CASE:-} != no_sm ]] || { echo 'Error from server (NotFound)' >&2; exit 1; }
    cat "$D/sm.json" ;;
  'get services -n test -l app=web -o json' | 'get services --all-namespaces -l app=web -o json') cat "$D/svc.json" ;;
  'get services -n other -l app=web -o json') echo '{"items":[{"metadata":{"name":"other-web","namespace":"other"},"spec":{"ports":[{"name":"metrics"}]}}]}' ;;
  'get services '*) echo '{"items":[]}' ;;
  '-n monitoring get services kps-prometheus -o json') cat "$D/psvc.json" ;;
  '-n monitoring get prometheuses.monitoring.coreos.com kps -o json') cat "$D/prom.json" ;;
  '-n test get servicemonitors.monitoring.coreos.com -l release=kps -o name' | '-n test get servicemonitors.monitoring.coreos.com -o name') cat "$D/selected" ;;
  'get namespaces -l team=a -o name' | 'get namespaces -o name') cat "$D/nslist" ;;
  'get --raw /api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/targets?state=active')
    [[ ${CASE:-} != no_prom ]] || exit 1
    # With a `later` file, the targets change on the third call: Prometheus reloads.
    n=$(( $(cat "$D/polls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$D/polls"
    if [[ -f $D/later ]] && (( n >= 3 )); then cat "$D/later"; else cat "$D/targets.json"; fi ;;
  *) exit 20 ;;
esac
STUB
  chmod +x "$D/kubectl"
  printf '#!/bin/bash\nexec /bin/sleep 0.1\n' > "$D/sleep"
  chmod +x "$D/sleep"
}

check_failure() {
  CASE="$1" run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* && "$output" != *"ASSERTION_RESULT: PASS"* ]]
  [[ "$output" == *"$2"* ]]
}

# tgt <pool> <health> [discovered-label overrides as JSON]: an active target of the Service `web`.
tgt() {
  jq -nc --arg p "$1" --arg h "$2" --argjson x "${3:-"{}"}" '{scrapePool:$p,health:$h,
    scrapeUrl:"http://10.0.0.5:9113/metrics",lastError:"",
    discoveredLabels:({__meta_kubernetes_namespace:"test",__meta_kubernetes_service_name:"web",
      __meta_kubernetes_endpoint_port_name:"metrics",__meta_kubernetes_pod_container_port_number:"9113",
      __meta_kubernetes_pod_container_port_name:"metrics",__metrics_path__:"/metrics",__scheme__:"http"} + $x)}'
}
# set_targets <target-json>...
set_targets() { printf '{"data":{"activeTargets":[%s]}}' "$(IFS=,; echo "$*")" > "$D/targets.json"; }

@test "servicemonitor-scraped is executable, carries DEPTH L3 and is registered at L3" {
  [ -x "$ASSERTS/servicemonitor-scraped.sh" ]
  grep -q '^# DEPTH: L3$' "$ASSERTS/servicemonitor-scraped.sh"
  grep -q '^servicemonitor-scraped: L3$' "$ASSERTS/registry.yaml"
}

@test "a matching selector, a real port name and an up target pass" {
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *'ASSERTION_DETAIL: {"servicemonitor":"test/web","selector":"app=web","matched_services":1,"targets_up":1}'* ]]
  [[ "${lines[-1]}" == "ASSERTION_RESULT: PASS" ]]
}

@test "a selector that matches no Service fails and names the selector" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"wrong"}},"namespaceSelector":{"matchNames":["test"]},
    "endpoints":[{"port":"metrics"}]}}' > "$D/sm.json"
  check_failure ok "ServiceMonitor test/web selector 'app=wrong' matches no Service in namespaces test"
}

@test "a selector that matches no Service fails before Prometheus is asked" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"wrong"}},"endpoints":[{"port":"metrics"}]}}' > "$D/sm.json"
  check_failure ok "matches no Service"
  run grep -q -- '--raw' "$D/log"
  [ "$status" -eq 1 ]
}

@test "a port name that no matched Service has fails" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"port":"prom"}]}}' > "$D/sm.json"
  check_failure ok "endpoint port 'prom' is not a port name on any matched Service (web)"
}

@test "an endpoint with neither port nor targetPort fails" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"path":"/metrics"}]}}' > "$D/sm.json"
  check_failure ok "neither port nor targetPort"
}

@test "a targetPort endpoint needs no Service port name" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"targetPort":9113}]}}' > "$D/sm.json"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "matchExpressions become one label selector" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"},"matchExpressions":[{"key":"tier","operator":"Exists"}]},
    "endpoints":[{"port":"metrics"}]}}' > "$D/sm.json"
  check_failure ok "selector 'app=web,tier' matches no Service"
}

@test "namespaceSelector matchNames outside the product namespace is searched" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"namespaceSelector":{"matchNames":["other"]},
    "endpoints":[{"port":"metrics"}]}}' > "$D/sm.json"
  set_targets "$(tgt serviceMonitor/test/web/0 up '{"__meta_kubernetes_namespace":"other","__meta_kubernetes_service_name":"other-web"}')"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *'"matched_services":1'* ]]
}

@test "namespaceSelector any lists Services in all namespaces" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"namespaceSelector":{"any":true},
    "endpoints":[{"port":"metrics"}]}}' > "$D/sm.json"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  grep -q -- 'get services --all-namespaces' "$D/log"
}

@test "a ServiceMonitor that Prometheus does not select fails with no target" {
  set_targets "$(tgt serviceMonitor/monitoring/kps-operator/0 up '{"__meta_kubernetes_namespace":"monitoring"}')"
  check_failure ok "Prometheus lists no active target for ServiceMonitor test/web"
}

@test "a target that is down fails with its last error" {
  set_targets "$(tgt serviceMonitor/test/web/0 down | jq -c '.lastError = "connection refused"')"
  check_failure ok "0 of 1 targets up (need 1 and none down): http://10.0.0.5:9113/metrics down connection refused"
}

@test "one down target fails even when another target is up" {
  set_targets "$(tgt serviceMonitor/test/web/0 up)" "$(tgt serviceMonitor/test/web/0 down | jq -c '.lastError = "timeout"')"
  check_failure ok "1 of 2 targets up"
}

@test "fewer up targets than min_targets fails" {
  sed -i.bak 's/    timeout: 1/    timeout: 1\n    min_targets: 2/' "$D/scenario.yaml"
  check_failure ok "1 of 1 targets up (need 2"
}

@test "a target of another ServiceMonitor whose name starts the same does not count" {
  set_targets "$(tgt serviceMonitor/test/web-extra/0 up)"
  check_failure ok "Prometheus lists no active target"
}

@test "a ServiceMonitor with no endpoints fails" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[]}}' > "$D/sm.json"
  check_failure ok "has no endpoints"
}

# The Prometheus resource is read from Kubernetes: no wait, no targets call.
@test "a Prometheus whose selector does not match the ServiceMonitor labels fails at once" {
  : > "$D/selected"
  check_failure ok "Prometheus monitoring/kps does not select ServiceMonitor test/web: its serviceMonitorSelector 'release=kps'"
  run grep -q -- '--raw' "$D/log"
  [ "$status" -eq 1 ]
}

@test "a Prometheus with no serviceMonitorSelector selects no ServiceMonitor" {
  echo '{"spec":{"serviceMonitorNamespaceSelector":{}}}' > "$D/prom.json"
  check_failure ok "has no serviceMonitorSelector"
}

@test "an empty serviceMonitorSelector selects every ServiceMonitor" {
  echo '{"spec":{"serviceMonitorSelector":{},"serviceMonitorNamespaceSelector":{}}}' > "$D/prom.json"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  grep -q -- '-n test get servicemonitors.monitoring.coreos.com -o name' "$D/log"
}

@test "a Prometheus with no namespace selector reads only its own namespace" {
  echo '{"spec":{"serviceMonitorSelector":{"matchLabels":{"release":"kps"}}}}' > "$D/prom.json"
  check_failure ok "no serviceMonitorNamespaceSelector, so it reads ServiceMonitors only in monitoring, not in test"
}

@test "a namespace selector that does not match the namespace labels fails" {
  echo '{"spec":{"serviceMonitorSelector":{"matchLabels":{"release":"kps"}},"serviceMonitorNamespaceSelector":{"matchLabels":{"team":"a"}}}}' > "$D/prom.json"
  : > "$D/nslist"
  check_failure ok "does not select namespace test: its serviceMonitorNamespaceSelector 'team=a'"
}

@test "a namespace selector that matches the namespace labels passes" {
  echo '{"spec":{"serviceMonitorSelector":{"matchLabels":{"release":"kps"}},"serviceMonitorNamespaceSelector":{"matchLabels":{"team":"a"}}}}' > "$D/prom.json"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "a Prometheus Service without the operator name selector fails" {
  echo '{"spec":{"selector":{"app":"x"}}}' > "$D/psvc.json"
  check_failure ok "has no operator.prometheus.io/name selector"
}

# A target of an older ServiceMonitor spec stays "up" until the config reload lands.
@test "an up target whose port number is not the targetPort now is stale and fails" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"targetPort":9999}]}}' > "$D/sm.json"
  check_failure ok "still lists 1 of 1 targets of ServiceMonitor test/web that do not match its current spec"
}

@test "a targetPort that is a port name is compared with the container port name" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"targetPort":"metrics"}]}}' > "$D/sm.json"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"targetPort":"other"}]}}' > "$D/sm.json"
  check_failure ok "do not match its current spec"
}

@test "an up target on an older port name is stale and fails" {
  set_targets "$(tgt serviceMonitor/test/web/0 up '{"__meta_kubernetes_endpoint_port_name":"http"}')"
  check_failure ok "do not match its current spec"
}

@test "an up target of a Service that the selector no longer matches is stale and fails" {
  set_targets "$(tgt serviceMonitor/test/web/0 up '{"__meta_kubernetes_service_name":"old-web"}')"
  check_failure ok "do not match its current spec"
}

@test "an up target in another namespace than the matched Service is stale and fails" {
  set_targets "$(tgt serviceMonitor/test/web/0 up '{"__meta_kubernetes_namespace":"old"}')"
  check_failure ok "do not match its current spec"
}

@test "an up target with an older path is stale and fails" {
  set_targets "$(tgt serviceMonitor/test/web/0 up '{"__metrics_path__":"/old"}')"
  check_failure ok "do not match its current spec"
}

@test "an endpoint path and scheme are compared with the target" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"port":"metrics","path":"/stats","scheme":"https"}]}}' > "$D/sm.json"
  check_failure ok "do not match its current spec"
  set_targets "$(tgt serviceMonitor/test/web/0 up '{"__metrics_path__":"/stats","__scheme__":"https"}')"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "an up target with an older scheme is stale and fails" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"port":"metrics","scheme":"https"}]}}' > "$D/sm.json"
  check_failure ok "do not match its current spec"
}

@test "an up target in a pool that has no endpoint index is stale and fails" {
  set_targets "$(tgt serviceMonitor/test/web/0 up)" "$(tgt serviceMonitor/test/web/x up)"
  check_failure ok "still lists 1 of 2 targets"
}

@test "an up target in a pool index that the spec no longer has is stale and fails" {
  set_targets "$(tgt serviceMonitor/test/web/0 up)" "$(tgt serviceMonitor/test/web/1 up)"
  check_failure ok "still lists 1 of 2 targets"
}

@test "an endpoint without a target fails even when the other endpoint is up" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"port":"metrics"},{"port":"http"}]}}' > "$D/sm.json"
  check_failure ok "has 2 endpoints but Prometheus lists targets for 1 of them"
}

@test "two endpoints with one target each pass" {
  echo '{"spec":{"selector":{"matchLabels":{"app":"web"}},"endpoints":[{"port":"metrics"},{"port":"http"}]}}' > "$D/sm.json"
  set_targets "$(tgt serviceMonitor/test/web/0 up)" \
    "$(tgt serviceMonitor/test/web/1 up '{"__meta_kubernetes_endpoint_port_name":"http"}')"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "a stale up target does not pass but a later reload that fixes it does" {
  sed -i.bak 's/    timeout: 1/    timeout: 30/' "$D/scenario.yaml"
  set_targets "$(tgt serviceMonitor/test/web/0 up '{"__meta_kubernetes_endpoint_port_name":"http"}')"
  printf '{"data":{"activeTargets":[%s]}}' "$(tgt serviceMonitor/test/web/0 up)" > "$D/later"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  (( $(cat "$D/polls") >= 3 ))
}

@test "an unreachable Prometheus API fails" {
  check_failure no_prom "Prometheus API on monitoring/kps-prometheus:9090 is unreachable"
}

@test "a missing ServiceMonitor fails" {
  check_failure no_sm "cannot read ServiceMonitor test/web"
}

@test "a namespace outside the product namespace is refused" {
  sed -i.bak 's/^    namespace: test$/    namespace: other/' "$D/scenario.yaml"
  check_failure ok "invalid namespace, name or port"
}
