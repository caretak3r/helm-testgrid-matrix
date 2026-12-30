#!/usr/bin/env bats
# The kubectl stub keeps the old Pods Terminating for TERM_SECS after a restart.
# The curl stub answers the load requests; CASE picks the failure to inject.
setup() {
  ASSERTS="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export D="$BATS_TEST_TMPDIR" KUBE_CONTEXT=kind-isolated NAMESPACE=test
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
  - type: graceful-drain
    namespace: test
    deployment: web
    service: web
    port: 8080
    path: /stream
    min_terminating_seconds: 4
    workers: 2
YAML
  echo '{"spec":{"replicas":2,"selector":{"matchLabels":{"app":"web"}},
    "template":{"spec":{"terminationGracePeriodSeconds":15}}},
    "status":{"readyReplicas":2,"updatedReplicas":2}}' > "$D/deploy"

  cat > "$D/kubectl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$*" >> "$D/log"
[[ "$1 $2" == "--context kind-isolated" ]] || exit 10
shift 2
if [[ $1 == proxy ]]; then
  [[ ${CASE:-} != no_proxy ]] || exit 1
  echo "$$" >> "$D/pids"
  echo 'Starting to serve on 127.0.0.1:32101'
  exec sleep 60
fi
[[ $1 == -n && $2 == test ]] || exit 11
shift 2
if [[ $1 == --request-timeout=10s ]]; then shift; fi
case "$*" in
  'get deployment web -o json') cat "$D/deploy" ;;
  'rollout restart deployment/web') date +%s > "$D/restarted" ;;
  'rollout status deployment/web --timeout='*) [[ ${CASE:-} != stuck_rollout ]] ;;
  'get pods -l app=web -o json')
    age=-1
    [[ ! -e "$D/restarted" ]] || age=$(( $(date +%s) - $(cat "$D/restarted") ))
    terminating=false
    (( age >= 0 && age < ${TERM_SECS:-4} )) && terminating=true
    jq -n --argjson t "$terminating" '{items: (
      [{metadata:{uid:"old-1"}},{metadata:{uid:"old-2"}}]
        | map(if $t then .metadata.deletionTimestamp="now" else . end))
      + [{metadata:{uid:"new-1"}}]}' ;;
  *) exit 20 ;;
esac
STUB
  cat > "$D/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
echo "$$" >> "$D/pids"
[[ "$*" == *'http://127.0.0.1:32101/api/v1/namespaces/test/services/web:8080/proxy/stream' ]] || exit 21
if [[ ! -e "$D/probed" ]]; then
  touch "$D/probed"
  [[ ${CASE:-} != baseline ]] || { echo 503; exit 0; }
  echo 200; exit 0
fi
sleep "${SLOW:-0.3}"
[[ ! -e "$D/restarted" ]] || case "${CASE:-}" in
  five_xx) echo 503; exit 0 ;;
  flood) seq 1 20000 | sed 's/.*/503/'; exit 0 ;;
  cut) echo 200; exit 18 ;;
esac
echo 200
STUB
  # BSD wc pads counts with spaces; mimic it.
  cat > "$D/wc" <<'STUB'
#!/usr/bin/env bash
out=$(PATH=${PATH#*:} wc "$@")
printf '%8s\n' "$out"
STUB
  chmod +x "$D/kubectl" "$D/curl" "$D/wc"
}

teardown() {
  if [[ -s "$D/pids" ]]; then
    while read -r pid; do
      ! kill -0 "$pid" 2>/dev/null || { echo "leaked child $pid"; return 1; }
    done < "$D/pids"
  fi
}

check_failure() {
  CASE="$1" run bash "$ASSERTS/graceful-drain.sh" "$D/scenario.yaml" 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* && "$output" != *"ASSERTION_RESULT: PASS"* ]]
  [[ "$output" == *"$2"* ]]
}

no_restart() {
  run grep -q 'rollout restart' "$D/log"
  [ "$status" -eq 1 ]
}

@test "graceful-drain is executable and registered at L3" {
  [ -x "$ASSERTS/graceful-drain.sh" ]
  grep -qx '# DEPTH: L3' "$ASSERTS/graceful-drain.sh"
  [ "$(yq '.graceful-drain' "$ASSERTS/registry.yaml")" = L3 ]
}

@test "graceful-drain passes when every request succeeds and old pods drain for the preStop time" {
  run "$ASSERTS/graceful-drain.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  sed -n 's/^ASSERTION_DETAIL: //p' <<< "$output" | jq -e '
    .deployment=="web" and .requests >= 4 and .drained_pods==2
    and .min_terminating_seconds==4 and .non_2xx==0'
  [ "$(grep -c 'rollout restart' "$D/log")" -eq 1 ]
  run grep -Eq ' delete | patch | scale | create ' "$D/log"
  [ "$status" -eq 1 ]
}

@test "graceful-drain refuses ambient contexts and a different product namespace" {
  KUBE_CONTEXT="" check_failure invalid 'KUBE_CONTEXT'
  NAMESPACE=other check_failure invalid 'namespace'
  [ ! -e "$D/log" ]
}

@test "graceful-drain rejects bad numeric, path and worker settings before touching the cluster" {
  check_bad() {
    cp "$D/scenario.yaml" "$D/orig"
    yq -i "$1" "$D/scenario.yaml"
    check_failure invalid "$2"
    cp "$D/orig" "$D/scenario.yaml"
  }
  check_bad '.asserts[1].path="stream"' 'invalid HTTP path or port'
  check_bad '.asserts[1].port=0' 'invalid HTTP path or port'
  check_bad '.asserts[1].min_terminating_seconds=0' 'must be positive'
  check_bad '.asserts[1].workers=99' 'workers 1-16'
  [ ! -e "$D/log" ]
}

@test "graceful-drain needs two ready replicas and a grace period that covers the drain" {
  echo '{"spec":{"replicas":1,"selector":{"matchLabels":{"app":"web"}},
    "template":{"spec":{"terminationGracePeriodSeconds":15}}},
    "status":{"readyReplicas":1,"updatedReplicas":1}}' > "$D/deploy"
  check_failure ok 'two or more Ready replicas'
  echo '{"spec":{"replicas":2,"selector":{"matchLabels":{"app":"web"}},
    "template":{"spec":{"terminationGracePeriodSeconds":15}}},
    "status":{"readyReplicas":1,"updatedReplicas":2}}' > "$D/deploy"
  check_failure ok 'two or more Ready replicas'
  echo '{"spec":{"replicas":2,"selector":{"matchLabels":{"app":"web"}},
    "template":{"spec":{"terminationGracePeriodSeconds":3}}},
    "status":{"readyReplicas":2,"updatedReplicas":2}}' > "$D/deploy"
  check_failure ok 'terminationGracePeriodSeconds 3 is below min_terminating_seconds 4'
  no_restart
}

@test "graceful-drain fails closed if the proxy or the baseline request fails" {
  check_failure no_proxy 'kubectl proxy exited'
  check_failure baseline 'baseline request'
  no_restart
}

@test "graceful-drain rejects a 503 during the restart" {
  check_failure five_xx 'requests failed during the rolling restart'
}

@test "graceful-drain prints an unpadded failure count even when wc pads" {
  CASE=five_xx run bash "$ASSERTS/graceful-drain.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 1 ]
  [[ "$output" =~ FAIL:\ [0-9]+\ of\ [0-9]+\ requests\ failed ]]
}

@test "graceful-drain reports a huge failure list and exits 1, not 141" {
  CASE=flood run bash "$ASSERTS/graceful-drain.sh" "$D/scenario.yaml" 1
  [ "$status" -eq 1 ]
  [[ "$output" =~ FAIL:\ [0-9]+\ of\ [0-9]+\ requests\ failed ]]
  [[ "$output" == *"ASSERTION_RESULT: FAIL"* ]]
}

@test "graceful-drain rejects a cut response that still reported HTTP 200" {
  check_failure cut 'requests failed during the rolling restart'
}

@test "graceful-drain rejects old pods that leave before the preStop drain time" {
  TERM_SECS=2 check_failure short 'below preStop drain of 4s'
  TERM_SECS=0 check_failure gone 'no old pod was observed Terminating'
}

@test "graceful-drain rejects a pod that outlives its grace period" {
  echo '{"spec":{"replicas":2,"selector":{"matchLabels":{"app":"web"}},
    "template":{"spec":{"terminationGracePeriodSeconds":1}}},
    "status":{"readyReplicas":2,"updatedReplicas":2}}' > "$D/deploy"
  yq -i '.asserts[1].min_terminating_seconds=1' "$D/scenario.yaml"
  TERM_SECS=6 check_failure late 'over its 1s grace period'
}

@test "graceful-drain fails when the rollout does not finish" {
  check_failure stuck_rollout 'did not finish'
}

@test "graceful-drain rejects a run too slow to produce real load" {
  yq -i '.asserts[1].workers=1' "$D/scenario.yaml"
  SLOW=8 check_failure slow 'requests ran; no real load'
}
