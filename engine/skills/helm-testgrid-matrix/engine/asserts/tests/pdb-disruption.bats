#!/usr/bin/env bats
# Both probe processes must overlap the eviction. Use files as barriers, not sleeps.
setup() {
  ASSERTS="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export D="$BATS_TEST_TMPDIR" KUBE_CONTEXT=kind-isolated RELEASE=shop NAMESPACE=test
  export PATH="$D:$PATH"
  cat > "$D/scenario.yaml" <<'YAML'
id: drain
cluster:
  provider: kind
product:
  chart: chart/
  release: shop
  namespace: test
asserts:
  - type: pods-ready
    namespace: test
  - type: pdb-disruption
    namespace: test
    pdb: web
    port: 8080
    path: /stream?seconds=5
YAML
  cat > "$D/budget" <<'JSON'
{"metadata":{"name":"web","namespace":"test","generation":2,"uid":"budget-1"},
 "spec":{"minAvailable":1,"selector":{"matchLabels":{"component":"web"}}},
 "status":{"observedGeneration":2,"desiredHealthy":1,"currentHealthy":2,"disruptionsAllowed":1}}
JSON
  jq -n '{items: ["a","b"] | map({
    metadata:{name:.,uid:("id-"+.),namespace:"test",
      labels:{"app.kubernetes.io/instance":"shop",component:"web"},
      ownerReferences:[{kind:"ReplicaSet",controller:true}]},
    status:{phase:"Running",conditions:[{type:"Ready",status:"True"}]},
    spec:{terminationGracePeriodSeconds:15,containers:[{name:"app",ports:[{containerPort:8080}],
      lifecycle:{preStop:{exec:{command:["sleep","6"]}}}}]}
  })}' > "$D/pods"

  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$D/log"
[[ "$1 $2 $3 $4" == "--context kind-isolated -n test" ]] || exit 10
shift 4
if [[ $1 == --request-timeout=10s ]]; then shift; fi
case "$*" in
  'get pdb web -o json')
    if [[ -e "$D/evicted" && ${CASE:-} != spare ]]; then
      jq '.status.disruptionsAllowed=0 | .status.currentHealthy=1' "$D/budget"
    else
      cat "$D/budget"
    fi ;;
  'get pods -l app.kubernetes.io/instance=shop -o json') cat "$D/pods" ;;
  'port-forward --address 127.0.0.1 pod/a :8080')
    echo "$$" >> "$D/pids"
    [[ ${CASE:-} != no_forward ]] || exit 1
    echo 'Forwarding from 127.0.0.1:32101 -> 8080'
    exec sleep 30 ;;
  'create --raw /api/v1/namespaces/test/pods/'*'/eviction'*)
    pod=${3#*/pods/}
    pod=${pod%%/*}
    [[ "$4 $5" == '-f -' ]] || exit 11
    jq -e --arg pod "$pod" '.apiVersion=="policy/v1" and .kind=="Eviction"
      and .metadata.namespace=="test" and .metadata.name==$pod
      and .deleteOptions.preconditions.uid==("id-"+$pod)' >/dev/null || exit 12
    if [[ "$pod" == a ]]; then
      [[ "$3" == */eviction && $(wc -l < "$D/requests") -eq 2 ]] || exit 13
      [[ ${CASE:-} != forbidden ]] || exit 14
      touch "$D/evicted"
      echo '{"status":"Success"}'
    else
      [[ "$pod" == b && "$3" == *'/eviction?dryRun=All' && -e "$D/evicted" ]] || exit 15
      touch "$D/second"
      case "${CASE:-}" in
        admitted) echo '{"status":"Success"}'; exit 0 ;;
        throttle) echo 'Error from server (TooManyRequests): slow down' >&2 ;;
        rbac) echo 'Error from server (Forbidden): cannot create pods/eviction' >&2 ;;
        *) echo "Error from server (TooManyRequests): Cannot evict pod as it would violate the pod's disruption budget." >&2 ;;
      esac
      exit 1
    fi ;;
  'get pod a -o json')
    [[ -e "$D/evicted" ]] || exit 16
    case "${CASE:-}" in
      unchanged) jq '.items[0]' "$D/pods" ;;
      replaced) jq '.items[0] | .metadata.uid="new" | .metadata.deletionTimestamp="now"' "$D/pods" ;;
      *) jq '.items[0] | .metadata.deletionTimestamp="now"' "$D/pods" ;;
    esac ;;
  'wait --for=delete pod/a --timeout='*) [[ ${CASE:-} != stuck ]] ;;
  'get events --field-selector involvedObject.uid=id-a,reason=FailedPreStopHook -o json')
    if [[ ${CASE:-} == bad_hook ]]; then echo '{"items":[{}]}'; else echo '{"items":[]}'; fi ;;
  *) exit 20 ;;
esac
STUB
  cat > "$D/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$$" >> "$D/pids"
[[ "$*" == *'http://127.0.0.1:32101/stream?seconds=5' ]] || exit 21
while [[ $# -gt 0 && "$1" != --dump-header ]]; do shift; done
echo "$2" >> "$D/requests"
printf 'HTTP/1.1 200 OK\r\nContent-Length: 32\r\n\r\n' > "$2"
if [[ ${CASE:-} != fast ]]; then
  until [[ -e "$D/second" ]]; do
    (( SECONDS < 15 )) || exit 28
    sleep 0.02
  done
fi
case "${CASE:-}" in
  truncated) echo 200; exit 18 ;;
  mixed) if [[ "$2" == "$(head -1 "$D/requests")" ]]; then echo 503; else echo 200; fi ;;
  *) echo 200 ;;
esac
STUB
  chmod +x "$D/kubectl" "$D/curl"
}

teardown() {
  if [[ -s "$D/pids" ]]; then
    while read -r pid; do
      ! kill -0 "$pid" 2>/dev/null || { echo "leaked child $pid"; return 1; }
    done < "$D/pids"
  fi
}

check_failure() {
  rm -f "$D/second" "$D/evicted" "$D/requests"
  CASE="$1" run bash "$ASSERTS/pdb-disruption.sh" "$D/scenario.yaml" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* && "$output" != *"ASSERTION_RESULT: PASS"* ]]
  [[ "$output" == *"$2"* ]]
}

no_evictions() {
  run grep -q 'create --raw' "$D/log"
  [ "$status" -eq 1 ]
}

@test "pdb-disruption is executable and registered at L3" {
  [ -x "$ASSERTS/pdb-disruption.sh" ]
  grep -qx '# DEPTH: L3' "$ASSERTS/pdb-disruption.sh"
  [ "$(yq '.pdb-disruption' "$ASSERTS/registry.yaml")" = L3 ]
}

@test "pdb-disruption drains two requests and proves a second eviction would breach minAvailable" {
  run "$ASSERTS/pdb-disruption.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  sed -n 's/^ASSERTION_DETAIL: //p' <<< "$output" | jq -e '
    .pdb=="web" and .evicted=="a" and .blocked=="b" and .grace_seconds==15
    and .http_codes==[200,200] and .http_5xx==0'
  [ "$(grep -c 'create --raw' "$D/log")" -eq 2 ]
  run grep -Eq ' delete | patch | scale ' "$D/log"
  [ "$status" -eq 1 ]
}

@test "pdb-disruption refuses ambient contexts and a different product namespace" {
  KUBE_CONTEXT="" check_failure invalid 'KUBE_CONTEXT'
  NAMESPACE=other check_failure invalid 'namespace'
  [ ! -e "$D/log" ]
}

@test "pdb-disruption rejects stale, exhausted or overprovisioned budgets before eviction" {
  cp -f "$D/budget" "$D/orig"
  for change in '.status.observedGeneration=1' '.status.disruptionsAllowed=0' \
    '.status.disruptionsAllowed=2' 'del(.spec.minAvailable)' 'del(.spec.selector)'; do
    jq "$change" "$D/orig" > "$D/budget"
    check_failure invalid 'budget'
  done
  no_evictions
}

@test "pdb-disruption excludes foreign, nonmatching, terminating and unready pods" {
  cp -f "$D/pods" "$D/orig"
  for change in '.metadata.labels.component="web-extra"' '.metadata.namespace="other"' \
    '.metadata.labels["app.kubernetes.io/instance"]="other"' '.metadata.deletionTimestamp="now"' \
    '.status.conditions[0].status="False"'; do
    jq ".items[1] |= ($change)" "$D/orig" > "$D/pods"
    check_failure invalid 'pods'
  done
  no_evictions
}

@test "pdb-disruption respects expression selectors and percentage minAvailable" {
  jq '.spec.minAvailable="50%" | .spec.selector.matchExpressions=[
    {key:"component",operator:"In",values:["web","api"]},
    {key:"component",operator:"NotIn",values:["db"]},
    {key:"component",operator:"Exists"},
    {key:"exclude",operator:"DoesNotExist"}]' "$D/budget" > "$D/updated"
  cp -f "$D/updated" "$D/budget"
  jq '.items[1].metadata.labels.exclude="yes"' "$D/pods" > "$D/excluded"
  cp -f "$D/pods" "$D/orig"
  cp -f "$D/excluded" "$D/pods"
  check_failure invalid 'pods'
  no_evictions
  cp -f "$D/orig" "$D/pods"
  run "$ASSERTS/pdb-disruption.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
}

@test "pdb-disruption requires positive grace and preStop on the serving container" {
  cp -f "$D/pods" "$D/orig"
  for change in '.terminationGracePeriodSeconds=0' 'del(.containers[0].lifecycle)' \
    '.containers[0].ports[0].containerPort=9090'; do
    jq ".items[].spec |= ($change)" "$D/orig" > "$D/pods"
    check_failure invalid 'preStop'
  done
  no_evictions
}

@test "pdb-disruption fails closed if port forwarding fails or requests finish before eviction" {
  check_failure no_forward 'port-forward'
  check_failure fast 'in-flight'
  no_evictions
}

@test "pdb-disruption observes termination of the evicted UID" {
  check_failure forbidden 'eviction'
  check_failure unchanged 'terminating'
  check_failure replaced 'terminating'
  [ ! -e "$D/second" ]
}

@test "pdb-disruption requires the first eviction to exhaust the same budget" {
  check_failure spare 'not exhausted'
  [ ! -e "$D/second" ]
}

@test "pdb-disruption rejects an accepted second eviction" {
  check_failure admitted 'admitted'
  [ -e "$D/second" ]
}

@test "pdb-disruption does not credit a generic 429 or RBAC error as a budget denial" {
  check_failure throttle 'denial'
  check_failure rbac 'denial'
}

@test "pdb-disruption rejects a 503 even when another request returns 200" {
  check_failure mixed '503'
}

@test "pdb-disruption rejects a truncated HTTP 200 response" {
  check_failure truncated 'drain'
}

@test "pdb-disruption fails on a failed hook or incomplete deletion" {
  check_failure bad_hook 'FailedPreStopHook'
  check_failure stuck 'deletion'
}
