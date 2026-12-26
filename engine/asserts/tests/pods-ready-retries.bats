#!/usr/bin/env bats
# Use the authored-only guard to exercise scenario loading without a cluster.
setup() {
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export PATH="$BATS_TEST_TMPDIR:$PATH" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export KUBE_CONTEXT=kind-test RELEASE=sample
  export SELECTOR='app.kubernetes.io/name in (prometheus, alertmanager),tier notin (dev),!paused'
  export CALLS="$BATS_TEST_TMPDIR/calls" DELAYS="$BATS_TEST_TMPDIR/delays"
  export WAIT_BACKOFF_SLEEP_CMD=record-delay
  : > "$DELAYS"
  INPUT="$BATS_TEST_TMPDIR/scenario.yaml"
  cat > "$INPUT" <<EOF
id: late-pods
cluster: {provider: gke}
product: {chart: chart, release: sample, namespace: sample}
asserts:
  - type: pods-ready
    namespace: monitoring
    selector: "$SELECTOR"
    timeout: 30s
EOF
  # Freeze wall time. wait_with_backoff advances its clock by each stubbed delay.
  printf '#!/bin/sh\necho 1000\n' > "$BATS_TEST_TMPDIR/date"
  cat > "$BATS_TEST_TMPDIR/record-delay" <<'EOF'
#!/bin/sh
echo "$1" >> "$DELAYS"
EOF
  cat > "$BATS_TEST_TMPDIR/helm" <<'EOF'
#!/bin/sh
echo helm >> "$CALLS"
EOF
  cat > "$BATS_TEST_TMPDIR/kubectl" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2 $3 $4 $5 $6 $7" == "--context kind-test get pods -n monitoring -l" ]] || exit 1
[[ "$8" == "$SELECTOR" ]] || exit 1
shift 8
attempt=$(wc -l < "$DELAYS")
case "$*" in
  "-o name")
    echo discover >> "$CALLS"
    if (( attempt >= ${ABSENT:-1} )); then echo pod/late; fi ;;
  "-o jsonpath="*)
    echo probe >> "$CALLS"
    if (( attempt >= ${READY:-2} )); then echo True; else echo False; fi ;;
  --no-headers) echo late ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$BATS_TEST_TMPDIR"/{date,record-delay,helm,kubectl}
}

@test "scenario load accepts set selectors and negation only in selector fields" {
  run "$ENGINE/scripts/run-scenario.sh" "$INPUT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"authored only"* ]]
  for char in '(' ')' ',' '!' ' '; do
    CHAR="$char" yq '.asserts[0].namespace = "a" + strenv(CHAR) + "b"' "$INPUT" > "$INPUT.bad"
    run "$ENGINE/scripts/run-scenario.sh" "$INPUT.bad"
    [ "$status" -ne 0 ]
    [[ "$output" == *"asserts[0].namespace"*"disallowed characters"* ]]
  done
  [ ! -d "$REPORTS_DIR" ]
}

@test "pods-ready keeps the set selector intact through absent, pending and Ready" {
  run "$ENGINE/asserts/pods-ready.sh" "$INPUT" 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS:"*"$SELECTOR"* ]]
  [ "$(cat "$DELAYS")" = $'1\n2' ]
  [ "$(cat "$CALLS")" = $'discover\ndiscover\nprobe\nprobe' ]
}

@test "pods-ready shares the explicit retry limit between discovery and readiness" {
  echo '    retries: 1' >> "$INPUT"
  run "$ENGINE/asserts/pods-ready.sh" "$INPUT" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"pods not Ready"* ]]
  [ "$(cat "$DELAYS")" = 1 ]
  [ "$(grep -c '^probe$' "$CALLS")" -eq 1 ]
}

@test "pods-ready retries zero matches only up to the timeout and never passes empty" {
  yq -i '.asserts[0].timeout = "5s"' "$INPUT"
  ABSENT=20 run "$ENGINE/asserts/pods-ready.sh" "$INPUT" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"0 release pods exist"* ]]
  [ "$(cat "$DELAYS")" = $'1\n2\n2' ]
  [ "$(cat "$CALLS")" = $'discover\ndiscover\ndiscover' ]
}

@test "pods-ready retries the default release selector when pods appear late" {
  yq -i 'del(.asserts[0].selector)' "$INPUT"
  SELECTOR=app.kubernetes.io/instance=sample run "$ENGINE/asserts/pods-ready.sh" "$INPUT" 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS:"*"app.kubernetes.io/instance=sample in ns/monitoring"* ]]
  [ "$(cat "$DELAYS")" = $'1\n2' ]
}

@test "pods-ready retries zero means one discovery attempt even with a long timeout" {
  echo '    retries: 0' >> "$INPUT"
  run "$ENGINE/asserts/pods-ready.sh" "$INPUT" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"0 release pods exist"* ]]
  [ "$(cat "$CALLS")" = discover ]
  [ ! -s "$DELAYS" ]
}

@test "pods-ready backoff stays capped past 64 attempts for an hour timeout" {
  yq -i '.asserts[0].timeout = "1h"' "$INPUT"
  ABSENT=0 READY=65 run "$ENGINE/asserts/pods-ready.sh" "$INPUT" 0
  [ "$status" -eq 0 ]
  [ "$(head -5 "$DELAYS")" = $'1\n2\n4\n8\n16' ]
  [ "$(grep -cx 30 "$DELAYS")" -eq 60 ]
}
