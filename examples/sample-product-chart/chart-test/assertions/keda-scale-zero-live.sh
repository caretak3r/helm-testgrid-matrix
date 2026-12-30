#!/usr/bin/env bash
# KEDA scale-to-zero and scale-from-zero live assertion (L3).
# Proves, for the release ScaledObject (metrics-api trigger on an in-cluster source):
#   1. it is Ready, allows zero replicas, and the worker Deployment sits at zero while the metric is 0
#   2. a metric of KEDA_SCALE_VALUE activates it: the worker scales from zero to the expected
#      replica count, all Ready, and KEDA owns an HPA for it
#   3. the metric back at 0 takes the worker to zero replicas again
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, ARTIFACTS_DIR or REPORT_DIR
# Optional: KEDA_SCALE_VALUE (default 3), KEDA_TIMEOUT_S (default 180)
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
VALUE="${KEDA_SCALE_VALUE:-3}"
TIMEOUT_S="${KEDA_TIMEOUT_S:-180}"
SO="${RELEASE}-worker"
WORKER="${RELEASE}-worker"
SOURCE="${RELEASE}-metric-source"
METRIC_FILE="/usr/share/nginx/html/metric.json"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} -n "${NS}" "$@"; }

[[ ${VALUE} =~ ^[1-9][0-9]*$ ]] || fail "KEDA_SCALE_VALUE must be a positive integer, got '${VALUE}'"

if [ -n "${ARTIFACTS_DIR:-}" ]; then
  EVIDENCE_DIR="${ARTIFACTS_DIR}/keda-scale-zero-live"
elif [ -n "${REPORT_DIR:-}" ]; then
  EVIDENCE_DIR="${REPORT_DIR}/artifacts/keda-scale-zero-live"
else
  fail "ARTIFACTS_DIR and REPORT_DIR are unset; the probe has nowhere to write evidence"
fi
mkdir -p "${EVIDENCE_DIR}"
TIMINGS="${EVIDENCE_DIR}/timings.txt"
: > "${TIMINGS}"

so_json() { kctl get scaledobject "${SO}" -o json; }
cond() { so_json | jq -r --arg t "$1" '[.status.conditions[]? | select(.type == $t) | .status][0] // "missing"'; }
spec_replicas() { kctl get deploy "${WORKER}" -o jsonpath='{.spec.replicas}'; }
ready_replicas() { local r; r=$(kctl get deploy "${WORKER}" -o jsonpath='{.status.readyReplicas}') || return; echo "${r:-0}"; }
worker_pods() { kctl get pods -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=worker" --no-headers 2>/dev/null | wc -l | tr -d ' '; }
set_metric() { kctl exec "deploy/${SOURCE}" -- sh -c "printf '{\"value\":%s}\n' '$1' > ${METRIC_FILE}" || fail "cannot write the metric value $1"; }
read_metric() { kctl exec "deploy/${SOURCE}" -- cat "${METRIC_FILE}" | jq -r '.value'; }

wait_until() { # wait_until <description> <function...>
  local what=$1 end
  shift
  end=$((SECONDS + TIMEOUT_S))
  until "$@"; do
    [ "${SECONDS}" -lt "${end}" ] || fail "timed out after ${TIMEOUT_S}s waiting for: ${what}"
    sleep 2
  done
}

echo "==> ScaledObject ${NS}/${SO} is Ready and allows zero replicas"
so=$(so_json 2>/dev/null) || fail "ScaledObject ${NS}/${SO} not found; is KEDA installed?"
[ "$(jq -r '.spec.minReplicaCount // "unset"' <<< "${so}")" = "0" ] || fail "ScaledObject ${SO} minReplicaCount is $(jq -r '.spec.minReplicaCount // "unset"' <<< "${so}"), expected 0"
[ "$(jq -r '.spec.triggers | length' <<< "${so}")" -ge 1 ] || fail "ScaledObject ${SO} has no trigger"
[ "$(jq -r '.spec.scaleTargetRef.name' <<< "${so}")" = "${WORKER}" ] || fail "ScaledObject ${SO} does not target Deployment ${WORKER}"
so_ready() { [ "$(cond Ready)" = "True" ]; }
wait_until "ScaledObject ${SO} Ready=True" so_ready
MAX=$(jq -r '.spec.maxReplicaCount // 100' <<< "${so}")
TARGET=$(jq -r '.spec.triggers[0].metadata.targetValue' <<< "${so}")
[[ ${TARGET} =~ ^[1-9][0-9]*$ ]] || fail "trigger targetValue '${TARGET}' is not a positive integer"
EXPECTED=$(( (VALUE + TARGET - 1) / TARGET ))
[ "${EXPECTED}" -le "${MAX}" ] || EXPECTED=${MAX}
pass "ScaledObject Ready, minReplicaCount 0, maxReplicaCount ${MAX}, targetValue ${TARGET}"

echo "==> Metric 0: the worker is at zero"
set_metric 0
[ "$(read_metric)" = "0" ] || fail "metric source did not take the value 0"
at_zero() { [ "$(spec_replicas)" = "0" ] && [ "$(worker_pods)" = "0" ] && [ "$(cond Active)" = "False" ]; }
wait_until "worker at zero replicas, no pod, ScaledObject Active=False" at_zero
pass "metric 0: worker has 0 replicas, 0 pods, ScaledObject Active=False"

echo "==> Metric ${VALUE}: scale from zero to ${EXPECTED}"
set_metric "${VALUE}"
[ "$(read_metric)" = "${VALUE}" ] || fail "metric source did not take the value ${VALUE}"
T0=${SECONDS}
first_ready() { [ "$(ready_replicas)" -ge 1 ] && [ "$(cond Active)" = "True" ]; }
wait_until "first Ready worker replica and ScaledObject Active=True" first_ready
echo "scale_from_zero_first_ready_s=$((SECONDS - T0))" >> "${TIMINGS}"
full() { [ "$(ready_replicas)" = "${EXPECTED}" ] && [ "$(spec_replicas)" = "${EXPECTED}" ]; }
wait_until "worker at ${EXPECTED} Ready replicas" full
echo "scale_from_zero_full_s=$((SECONDS - T0))" >> "${TIMINGS}"
HPA=$(kctl get hpa -l "scaledobject.keda.sh/name=${SO}" -o name | head -n 1)
[ -n "${HPA}" ] || fail "KEDA did not create an HPA for ScaledObject ${SO}"
pass "metric ${VALUE}: worker scaled from 0 to ${EXPECTED} Ready replicas in $((SECONDS - T0))s; KEDA owns ${HPA}"

echo "==> Metric 0 again: scale to zero"
set_metric 0
[ "$(read_metric)" = "0" ] || fail "metric source did not take the value 0"
T1=${SECONDS}
wait_until "worker back at zero replicas, no pod, ScaledObject Active=False" at_zero
echo "scale_to_zero_s=$((SECONDS - T1))" >> "${TIMINGS}"
pass "metric 0: worker back at 0 replicas and 0 pods in $((SECONDS - T1))s"

echo "ASSERTION_DEPTH: L3"
pass "KEDA scaled ${WORKER} from zero to ${EXPECTED} and back to zero"
echo "Evidence: ${EVIDENCE_DIR}"
