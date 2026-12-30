#!/usr/bin/env bats
# The kubectl stub plays the API server: one ServiceMonitor, a Service list that
# only answers the selector `app=web`, and the Prometheus targets API. CASE picks
# the failure to inject.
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
  echo '{"items":[{"metadata":{"name":"web"},"spec":{"ports":[{"name":"http"},{"name":"metrics"}]}}]}' > "$D/svc.json"
  echo '{"data":{"activeTargets":[
    {"scrapePool":"serviceMonitor/test/web/0","health":"up","scrapeUrl":"http://10.0.0.5:9113/metrics","lastError":""},
    {"scrapePool":"serviceMonitor/monitoring/kps-operator/0","health":"down","scrapeUrl":"x","lastError":"other"}]}}' > "$D/targets.json"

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
  'get services -n other -l app=web -o json') echo '{"items":[{"metadata":{"name":"other-web"},"spec":{"ports":[{"name":"metrics"}]}}]}' ;;
  'get services '*) echo '{"items":[]}' ;;
  'get --raw /api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/targets?state=active')
    [[ ${CASE:-} != no_prom ]] || exit 1
    cat "$D/targets.json" ;;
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

set_targets() { echo "$1" > "$D/targets.json"; }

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
  set_targets '{"data":{"activeTargets":[{"scrapePool":"serviceMonitor/test/web/0","health":"up"}]}}'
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
  set_targets '{"data":{"activeTargets":[{"scrapePool":"serviceMonitor/monitoring/kps-operator/0","health":"up"}]}}'
  check_failure ok "Prometheus lists no active target for ServiceMonitor test/web"
}

@test "a target that is down fails with its last error" {
  set_targets '{"data":{"activeTargets":[{"scrapePool":"serviceMonitor/test/web/0","health":"down","scrapeUrl":"http://10.0.0.5:9113/metrics","lastError":"connection refused"}]}}'
  check_failure ok "0 of 1 targets up (need 1 and none down): http://10.0.0.5:9113/metrics down connection refused"
}

@test "one down target fails even when another target is up" {
  set_targets '{"data":{"activeTargets":[
    {"scrapePool":"serviceMonitor/test/web/0","health":"up"},
    {"scrapePool":"serviceMonitor/test/web/0","health":"down","scrapeUrl":"u","lastError":"timeout"}]}}'
  check_failure ok "1 of 2 targets up"
}

@test "fewer up targets than min_targets fails" {
  sed -i.bak 's/    timeout: 1/    timeout: 1\n    min_targets: 2/' "$D/scenario.yaml"
  check_failure ok "1 of 1 targets up (need 2"
}

@test "a target of another ServiceMonitor whose name starts the same does not count" {
  set_targets '{"data":{"activeTargets":[{"scrapePool":"serviceMonitor/test/web-extra/0","health":"up"}]}}'
  check_failure ok "Prometheus lists no active target"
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
