#!/usr/bin/env bats
# The kubectl stub plays the API server: one ServiceMonitor, a Service list that
# only answers the selector `app=web`, the Prometheus resource that selects
# ServiceMonitors with `release=kps`, and the Prometheus targets API. CASE picks the
# failure to inject. A target counts only when it matches the current ServiceMonitor
# spec, so `tgt` builds targets with the discovered labels Prometheus gives. The stub adds a
# managedFields entry (time in $D/mf_time) to the ServiceMonitor, and Prometheus answers
# runtimeinfo from $D/runtime.json: its lastConfigTime must be after the spec change. The
# operator Secret (written at $D/sec_time) holds $D/gen.json as YAML (a bare `replacement: 0` is a
# number); the running config is $D/run.json.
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
  echo 2026-01-01T00:00:00Z > "$D/mf_time"
  set_runtime 2026-01-01T00:05:00Z
  echo 2026-01-01T00:02:00Z > "$D/sec_time"
  set_cfg gen '[{"action":"keep","source_labels":["a"],"regex":"(web);true"},{"action":"replace","regex":"$(SHARD);|.+;.+","replacement":"$(SHARD)"}]'
  set_cfg run '[{"action":"keep","source_labels":["a"],"regex":"(web);true"},{"action":"replace","regex":"0;|.+;.+","replacement":"0"}]'
  set_targets "$(tgt serviceMonitor/test/web/0 up)" "$(tgt serviceMonitor/monitoring/kps-operator/0 down '{"__meta_kubernetes_namespace":"monitoring"}')"

  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$D/log"
[[ "$1 $2 $3" == "--context kind-isolated --request-timeout=15s" ]] || exit 10
shift 3
case "$*" in
  '-n test get servicemonitors.monitoring.coreos.com web --show-managed-fields -o json')
    [[ ${CASE:-} != no_sm ]] || { echo 'Error from server (NotFound)' >&2; exit 1; }
    jq -c --arg t "$(cat "$D/mf_time")" '.metadata.managedFields //= [
      {manager:"kubectl-patch",operation:"Update",time:$t,fieldsType:"FieldsV1",fieldsV1:{"f:spec":{}}},
      {manager:"prometheus-operator",operation:"Update",subresource:"status",time:"2030-01-01T00:00:00Z",fieldsType:"FieldsV1",fieldsV1:{"f:status":{}}}]' "$D/sm.json" ;;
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
  'get --raw /api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/status/runtimeinfo')
    [[ ${CASE:-} != no_runtime ]] || exit 1
    # With a `runtime_later` file, the config load time changes from the third poll on.
    if [[ -f $D/runtime_later ]] && (( $(cat "$D/polls") >= 3 )); then cat "$D/runtime_later"; else cat "$D/runtime.json"; fi ;;
  '-n monitoring get secret prometheus-kps --show-managed-fields -o json')
    [[ ${CASE:-} != no_secret ]] || { echo 'Error from server (NotFound)' >&2; exit 1; }
    jq -nc --arg t "$(cat "$D/sec_time")" --arg g "$(yq -o=yaml -P . "$D/gen.json" | gzip -c | base64 | tr -d '\n')" \
      '{metadata:{managedFields:[{manager:"PrometheusOperator",operation:"Update",time:$t}]},data:{"prometheus.yaml.gz":$g}}' ;;
  'get --raw /api/v1/namespaces/monitoring/services/kps-prometheus:9090/proxy/api/v1/status/config')
    [[ ${CASE:-} != no_config ]] || exit 1
    # With a `run_later` file, the running config changes from the third poll on.
    f=$D/run.json; if [[ -f $D/run_later ]] && (( $(cat "$D/polls") >= 3 )); then f=$D/run_later; fi
    jq -Rsc '{status:"success",data:{yaml:.}}' "$f" ;;
  *) exit 20 ;;
esac
STUB
  chmod +x "$D/kubectl"
  printf '#!/bin/bash\nexec /bin/sleep 0.1\n' > "$D/sleep"
  chmod +x "$D/sleep"
}

# A persistent failure must end at the assert deadline; a script that loops forever is killed here.
check_failure() {
  CASE="$1" run timeout 30 bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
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
# set_runtime <lastConfigTime> [reloadConfigSuccess, default true] [file, default runtime.json]
set_runtime() {
  jq -nc --arg t "$1" --argjson ok "${2:-true}" '{status:"success",data:{reloadConfigSuccess:$ok,lastConfigTime:$t}}' > "$D/${3:-runtime.json}"
}

# set_cfg gen|run|<file> <relabel_configs JSON>: the scrape jobs of the ServiceMonitor `web`, one job of
# `web2` (another ServiceMonitor that starts the same) and, as the running config, the defaults Prometheus adds.
set_cfg() {
  local file=$1.json; [[ $1 == gen || $1 == run ]] || file=$1
  jq -nc --argjson r "$2" --argjson run "$([[ $1 == gen ]] && echo false || echo true)" '
    def d: if $run then map(. + {separator:";"}) else . end;
    {scrape_configs:[{job_name:"serviceMonitor/test/web/0",scrape_interval:"30s",relabel_configs:($r | d)}
      + (if $run then {follow_redirects:true} else {honor_labels:false} end),
      {job_name:"serviceMonitor/test/web2/0",relabel_configs:[]}]}' > "$D/$file"
}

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

# Prometheus keeps scraping the old target until it loads a config made after the edit, and a
# target can match the current spec on every compared field while a field that is not
# compared (relabelings, params, interval ...) changed. So the config load time is a gate.
@test "a config loaded before the spec of the ServiceMonitor last changed fails although the target matches" {
  set_runtime 2025-12-31T23:59:59Z
  check_failure ok "Prometheus monitoring/kps-prometheus has not loaded a config since the spec of ServiceMonitor test/web last changed"
  [[ "$output" == *"last config load 2025-12-31T23:59:59Z (reloadConfigSuccess=true)"* ]]
}

@test "a config loaded in the same second as the spec change fails and one second later passes" {
  set_runtime 2026-01-01T00:00:00Z
  check_failure ok "has not loaded a config since the spec"
  set_runtime 2026-01-01T00:00:01Z
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "a fractional load time is compared by its whole second" {
  set_runtime 2026-01-01T00:00:00.999999999Z
  check_failure ok "has not loaded a config since the spec"
  set_runtime 2026-01-01T00:00:01.000000001Z
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "a load time with a UTC offset is converted before the comparison" {
  set_runtime 2026-01-01T05:30:00+05:30
  check_failure ok "has not loaded a config since the spec"
  set_runtime 2026-01-01T05:30:01+05:30
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  set_runtime 2025-12-31T23:00:00-01:00
  check_failure ok "has not loaded a config since the spec"
  set_runtime 2025-12-31T23:00:01-01:00
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "a failed last reload fails although its time is after the spec change" {
  set_runtime 2026-01-01T00:05:00Z false
  check_failure ok "last config load 2026-01-01T00:05:00Z (reloadConfigSuccess=false)"
}

@test "a runtimeinfo reply that is not JSON, has no load time or no success flag fails" {
  echo 'not json' > "$D/runtime.json"
  check_failure ok "has not loaded a config since the spec"
  [[ "$output" == *"last config load unreadable"* ]]
  echo '{"data":{"reloadConfigSuccess":true}}' > "$D/runtime.json"
  check_failure ok "has not loaded a config since the spec"
  echo '{"data":{"lastConfigTime":"2026-01-01T00:05:00Z"}}' > "$D/runtime.json"
  check_failure ok "has not loaded a config since the spec"
  echo '{"data":{"reloadConfigSuccess":true,"lastConfigTime":"yesterday"}}' > "$D/runtime.json"
  check_failure ok "has not loaded a config since the spec"
}

@test "a runtimeinfo call that fails does not pass" {
  check_failure no_runtime "has not loaded a config since the spec"
  [[ "$output" == *"last config load unknown"* ]]
}

@test "a config load that lands on a later poll lets the assert pass" {
  sed -i.bak 's/    timeout: 1/    timeout: 30/' "$D/scenario.yaml"
  set_runtime 2025-12-31T00:00:00Z
  set_runtime 2026-01-01T00:05:00Z true runtime_later
  run timeout 30 bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  (( $(cat "$D/polls") >= 3 ))
}

# managedFields: the newest entry that owns spec fields counts; the status subresource and
# an entry that owns only metadata do not.
mf() { jq -nc --arg t "$1" --arg f "$2" --arg s "${3:-}" '{manager:"m",operation:"Update",time:$t,fieldsType:"FieldsV1",fieldsV1:{($f):{}}} + (if $s == "" then {} else {subresource:$s} end)'; }
sm_with_managed_fields() {
  jq -c --argjson mf "[$(IFS=,; echo "$*")]" '.metadata.managedFields = $mf' "$D/sm.json" > "$D/sm.tmp" && mv "$D/sm.tmp" "$D/sm.json"
}

@test "the newest managedFields entry that owns spec fields is the spec change time" {
  sm_with_managed_fields "$(mf 2026-01-01T00:00:00Z f:spec)" "$(mf 2026-01-01T00:10:00Z f:spec)"
  check_failure ok "has not loaded a config since the spec"
  sm_with_managed_fields "$(mf 2026-01-01T00:10:00Z f:spec)" "$(mf 2026-01-01T00:00:00Z f:spec)"
  check_failure ok "has not loaded a config since the spec"
}

@test "a label edit and the operator status write do not move the spec change time" {
  sm_with_managed_fields "$(mf 2026-01-01T00:00:00Z f:spec)" "$(mf 2026-01-02T00:00:00Z f:metadata)" \
    "$(mf 2026-01-03T00:00:00Z f:status status)"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "a ServiceMonitor with no managedFields entry that owns spec fields fails" {
  sm_with_managed_fields "$(mf 2026-01-01T00:00:00Z f:metadata)"
  check_failure ok "cannot tell when the spec of ServiceMonitor test/web last changed"
}

@test "the ServiceMonitor is read with its managedFields" {
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  grep -q -- 'web --show-managed-fields -o json' "$D/log"
  grep -q -- 'proxy/api/v1/status/runtimeinfo' "$D/log"
}

# Gate 2: the running config holds the scrape jobs of the Secret the operator wrote.
@test "a running config that lacks a relabeling of the Secret fails" {
  set_cfg gen '[{"action":"keep","source_labels":["a"],"regex":"(web);true"},{"action":"drop","regex":".*"}]'
  set_cfg run '[{"action":"keep","source_labels":["a"],"regex":"(web);true"}]'
  check_failure ok "runs a config whose scrape jobs for ServiceMonitor test/web differ from the Secret prometheus-kps"
}

@test "a running config with a relabeling more than the Secret fails" {
  set_cfg run '[{"action":"keep","source_labels":["a"],"regex":"(web);true"},{"action":"replace","regex":"0;|.+;.+","replacement":"0"},{"action":"drop","regex":".*"}]'
  check_failure ok "differ from the Secret prometheus-kps"
}

@test "a running value that differs from the Secret fails" {
  set_cfg run '[{"action":"keep","source_labels":["a"],"regex":"(web);false"}]'
  check_failure ok "differ from the Secret prometheus-kps"
}

@test "a running config without the job of the ServiceMonitor fails" {
  echo '{"scrape_configs":[{"job_name":"serviceMonitor/test/web2/0"}]}' > "$D/run.json"
  check_failure ok "differ from the Secret prometheus-kps"
}

@test "a Secret without a job of the ServiceMonitor fails" {
  echo '{"scrape_configs":[{"job_name":"serviceMonitor/test/web2/0"}]}' > "$D/gen.json"
  check_failure ok "differ from the Secret prometheus-kps"
}

@test "an unrelated reload of the old config after the edit does not pass until the new config loads" {
  sed -i.bak 's/    timeout: 1/    timeout: 30/' "$D/scenario.yaml"
  set_cfg gen '[{"action":"drop","regex":".*"}]'
  set_cfg run '[{"action":"keep","source_labels":["a"]}]'
  set_cfg run_later '[{"action":"drop","regex":".*"}]'
  run timeout 30 bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  (( $(cat "$D/polls") >= 3 ))
}

@test "a Secret written before the last spec change fails" {
  echo 2025-12-31T23:59:59Z > "$D/sec_time"
  check_failure ok "differ from the Secret prometheus-kps the operator wrote (or the Secret is older than the last spec change, epoch"
}

@test "a Secret written in the second of the spec change passes" {
  echo 2026-01-01T00:00:00Z > "$D/sec_time"
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
}

@test "Prometheus defaults, a shard placeholder and an unrelated job do not fail" {
  run bash "$ASSERTS/servicemonitor-scraped.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  grep -q -- 'proxy/api/v1/status/config' "$D/log"
  grep -q -- 'get secret prometheus-kps' "$D/log"
}

@test "an unreadable Secret or running config does not pass" {
  check_failure no_secret "differ from the Secret prometheus-kps"
  check_failure no_config "differ from the Secret prometheus-kps"
}

# A pool index past the spec has no endpoint to compare. With no discovered container port
# name it would equal the null targetPort of the missing endpoint and look current.
@test "an up target in a pool past the last endpoint with no container port name is stale" {
  set_targets "$(tgt serviceMonitor/test/web/1 up '{"__meta_kubernetes_pod_container_port_name":null}')"
  check_failure ok "still lists 1 of 1 targets of ServiceMonitor test/web that do not match its current spec"
}
