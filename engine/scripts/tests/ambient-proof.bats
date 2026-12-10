#!/usr/bin/env bats

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ROOT_DIR="$(cd "$TESTS_DIR/../../.." && pwd)"
  ASSERTION="$ROOT_DIR/examples/sample-product-chart/chart-test/assertions/istio-ambient-live.sh"

  WORK_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/ambient-proof-XXXXXX")"
  FAKE_BIN="$WORK_DIR/bin"
  ARTIFACTS_DIR="$WORK_DIR/artifacts"
  mkdir -p "$FAKE_BIN" "$ARTIFACTS_DIR"

  export ARTIFACTS_DIR
  export AMBIENT_CALLS="$WORK_DIR/kubectl-calls.log"
  export AMBIENT_CURL_STATE="$WORK_DIR/curl-count"
  export AMBIENT_TEST_CASE=valid
  export PATH="$FAKE_BIN:$PATH"

  # Whole-second retry backoffs are skipped to keep the suite fast; sub-second
  # polls really elapse so readiness budgets keep their meaning.
  cat > "$FAKE_BIN/sleep" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in 0.*) exec /bin/sleep "$1" ;; esac
exit 0
EOF

  cat > "$FAKE_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$AMBIENT_CALLS"

if [ "${1:-}" != "--context" ] || [ "${2:-}" != "ambient-test" ]; then
  echo "kubectl stub requires --context ambient-test" >&2
  exit 64
fi
shift 2
args=" $* "

if [[ "$args" == *" port-forward "* ]]; then
  # Real kubectl prints these only after the tunnel is up. 1.5s outlasts the
  # probe's 50 readiness polls when sleep is a no-op, but sits well inside its
  # real 5s budget — so this fails deterministically if waits stop elapsing.
  /bin/sleep 1.5
  echo "Forwarding from 127.0.0.1:41000 -> 15000"
  echo "Forwarding from 127.0.0.1:41020 -> 15020"
  trap 'exit 0' TERM INT HUP
  while :; do /bin/sleep 1; done
elif [[ "$args" == *" get daemonset ztunnel -o name "* ]]; then
  echo "daemonset.apps/ztunnel"
elif [[ "$args" == *" get pods -l app=ztunnel "* && "$args" == *"status.conditions"* ]]; then
  echo "True"
elif [[ "$args" == *" get pods -l app=ztunnel "* && "$args" == *"spec.nodeName=worker-a,status.phase=Running"* ]]; then
  echo "ztunnel-a"
elif [[ "$args" == *" get pods -l app=istiod "* ]]; then
  echo "True"
elif [[ "$args" == *" get pods -l k8s-app=istio-cni-node "* ]]; then
  echo "True"
elif [[ "$args" == *" get ns sample "* && "$args" == *"metadata.labels.istio"* ]]; then
  if [ "$AMBIENT_TEST_CASE" != "annotation-only" ]; then
    echo "ambient"
  fi
elif [[ "$args" == *" get ns sample "* && "$args" == *"metadata.annotations.istio"* ]]; then
  if [ "$AMBIENT_TEST_CASE" = "annotation-only" ]; then
    echo "ambient"
  fi
elif [[ "$args" == *" get ns sample -o yaml "* ]]; then
  cat <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: sample
  labels:
    istio.io/dataplane-mode: ambient
YAML
elif [[ "$args" == *" get pods -l app.kubernetes.io/instance=sample "* && "$args" == *"metadata.name"* ]]; then
  echo "sample-abc"
elif [[ "$args" == *" get pods -l app.kubernetes.io/instance=sample -o yaml "* ]]; then
  cat <<'YAML'
apiVersion: v1
kind: List
items:
  - metadata:
      name: sample-abc
      namespace: sample
YAML
elif [[ "$args" == *" get pod sample-abc "* && "$args" == *"spec.containers"* ]]; then
  echo "app"
elif [[ "$args" == *" get pod sample-abc "* && "$args" == *"/redirection"* ]]; then
  echo "enabled"
elif [[ "$args" == *" get pod sample-abc "* && "$args" == *"status.podIP"* ]]; then
  echo "10.0.0.20"
elif [[ "$args" == *" get pod sample-abc "* && "$args" == *"ownerReferences"* ]]; then
  echo "sample-rs"
elif [[ "$args" == *" get replicaset sample-rs "* ]]; then
  echo "sample"
elif [[ "$args" == *" get service sample "* ]]; then
  echo "sample"
elif [[ "$args" == *" run ct-ambient-live-probe-"* ]]; then
  exit 0
elif [[ "$args" == *" wait pod ct-ambient-live-probe-"* ]]; then
  exit 0
elif [[ "$args" == *" get pod ct-ambient-live-probe-"* && "$args" == *"spec.containers"* ]]; then
  echo "probe"
elif [[ "$args" == *" get pod ct-ambient-live-probe-"* && "$args" == *"spec.nodeName"* ]]; then
  echo "worker-a"
elif [[ "$args" == *" exec ct-ambient-live-probe-"* ]]; then
  echo "200"
elif [[ "$args" == *" delete pod ct-ambient-live-probe-"* ]]; then
  exit 0
else
  echo "unhandled kubectl call:$args" >&2
  exit 64
fi
EOF

  cat > "$FAKE_BIN/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
url="${!#}"

case "$url" in
  */config_dump)
    if [ "$AMBIENT_TEST_CASE" = "absent-interface" ]; then
      exit 22
    fi
    if [ "$AMBIENT_TEST_CASE" = "unrelated-workload" ]; then
      cat <<'JSON'
{"workloads":{"/10.0.0.99":{"namespace":"other","name":"other-pod","workloadName":"other","workloadIps":["10.0.0.99"]}}}
JSON
    else
      cat <<'JSON'
{"workloads":{"/10.0.0.20":{"namespace":"sample","name":"sample-abc","workloadName":"sample","workloadIps":["10.0.0.20"]}}}
JSON
    fi
    ;;
  */metrics)
    count=0
    if [ -f "$AMBIENT_CURL_STATE" ]; then
      count=$(cat "$AMBIENT_CURL_STATE")
    fi
    count=$((count + 1))
    printf '%s\n' "$count" > "$AMBIENT_CURL_STATE"

    if [ "$AMBIENT_TEST_CASE" = "unrelated-metrics" ]; then
      echo 'istio_tcp_connections_opened_total{reporter="source",destination_service="other.other.svc.cluster.local",destination_service_name="other",destination_service_namespace="other",destination_workload="other",destination_workload_namespace="other",connection_security_policy="mutual_tls"} 99'
    elif [ "$count" -eq 1 ]; then
      echo 'istio_tcp_connections_opened_total{reporter="source",destination_service="sample.sample.svc.cluster.local",destination_service_name="sample",destination_service_namespace="sample",destination_workload="sample",destination_workload_namespace="sample",connection_security_policy="mutual_tls"} 2'
    else
      echo 'istio_tcp_connections_opened_total{reporter="source",destination_service="sample.sample.svc.cluster.local",destination_service_name="sample",destination_service_namespace="sample",destination_workload="sample",destination_workload_namespace="sample",connection_security_policy="mutual_tls"} 3'
    fi
    ;;
  *)
    echo "unexpected curl URL: $url" >&2
    exit 64
    ;;
esac
EOF

  chmod +x "$FAKE_BIN/sleep" "$FAKE_BIN/kubectl" "$FAKE_BIN/curl"
}

teardown() {
  rm -rf "$WORK_DIR"
}

run_assertion() {
  run env \
    NAMESPACE=sample \
    RELEASE=sample \
    KUBE_CONTEXT=ambient-test \
    ARTIFACTS_DIR="$ARTIFACTS_DIR" \
    bash "$ASSERTION"
  printf '%s\n' "status=$status" "$output" "--- calls:" "$(tail -5 "$AMBIENT_CALLS" 2>/dev/null)" "--- curl-count: $(cat "$AMBIENT_CURL_STATE" 2>/dev/null)" "--- awk: $(command -v awk) $(readlink -f "$(command -v awk)")" | sed 's/^/# DIAG /' >&3
}

@test "annotation-only namespace cannot pass ambient enrollment" {
  export AMBIENT_TEST_CASE=annotation-only

  run_assertion

  [ "$status" -ne 0 ]
  [[ "$output" == *"Namespace sample label istio.io/dataplane-mode="* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
}

@test "unrelated workload config cannot satisfy target enrollment" {
  export AMBIENT_TEST_CASE=unrelated-workload

  run_assertion

  [ "$status" -ne 0 ]
  [[ "$output" == *"target sample/sample-abc (10.0.0.20) was not found"* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
}

@test "unrelated mutual TLS metrics cannot satisfy target traffic proof" {
  export AMBIENT_TEST_CASE=unrelated-metrics

  run_assertion

  [ "$status" -ne 0 ]
  [[ "$output" == *"no new mutual_tls ztunnel connection metric tied to sample/sample"* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
}

@test "missing supported ztunnel interface fails closed" {
  export AMBIENT_TEST_CASE=absent-interface

  run_assertion

  [ "$status" -ne 0 ]
  [[ "$output" == *"supported ztunnel admin /config_dump interface is unavailable"* ]]
  [[ "$output" != *"ASSERTION_RESULT: PASS"* ]]
}

@test "target config plus increasing target-bound mutual TLS metric passes" {
  run_assertion

  [ "$status" -eq 0 ]
  [[ "$output" == *"Target-bound mutual_tls connection counter increased 2 -> 3"* ]]
  [[ "$output" == *"ASSERTION_RESULT: PASS"* ]]
  [ -s "$ARTIFACTS_DIR/ambient-proof/ztunnel-config.json" ]
  [ -s "$ARTIFACTS_DIR/ambient-proof/ztunnel-metrics-before.prom" ]
  [ -s "$ARTIFACTS_DIR/ambient-proof/ztunnel-metrics-after.prom" ]
  grep -q '^mutual_tls_connections_before=2$' "$ARTIFACTS_DIR/ambient-proof/target-evidence.txt"
  grep -q '^mutual_tls_connections_after=3$' "$ARTIFACTS_DIR/ambient-proof/target-evidence.txt"
  grep -q '^--context ambient-test -n istio-system port-forward ' "$AMBIENT_CALLS"
  grep -q '^--context ambient-test -n sample delete pod ct-ambient-live-probe-' "$AMBIENT_CALLS"
}
