#!/usr/bin/env bash
# VPA update-mode live assertion (L3).
# Proves, on three workloads of one release that each have a VPA:
#   observe  (updateMode Off)       a recommendation appears, no pod is changed or evicted
#   initial  (updateMode Initial)   running pods are kept; a replacement pod is created with
#                                   the recommended requests by the admission controller
#   recreate (updateMode Recreate)  the updater evicts pods and the replacements carry the
#                                   recommended requests
# Auto is the deprecated name of Recreate, so the probe uses Recreate.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, ARTIFACTS_DIR or REPORT_DIR
# Optional: VPA_REC_TIMEOUT_S (default 180), VPA_EVICT_TIMEOUT_S (default 180),
#           VPA_HOLD_S (default 45; at least three updater intervals),
#           VPA_REPLACE_TIMEOUT_S (default 120)
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
REC_TIMEOUT_S="${VPA_REC_TIMEOUT_S:-180}"
EVICT_TIMEOUT_S="${VPA_EVICT_TIMEOUT_S:-180}"
HOLD_S="${VPA_HOLD_S:-45}"
REPLACE_TIMEOUT_S="${VPA_REPLACE_TIMEOUT_S:-120}"
INST="app.kubernetes.io/instance=${RELEASE}"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} -n "${NS}" "$@"; }

if [ -n "${ARTIFACTS_DIR:-}" ]; then
  EVIDENCE_DIR="${ARTIFACTS_DIR}/vpa-update-modes-live"
elif [ -n "${REPORT_DIR:-}" ]; then
  EVIDENCE_DIR="${REPORT_DIR}/artifacts/vpa-update-modes-live"
else
  fail "ARTIFACTS_DIR and REPORT_DIR are unset; the probe has nowhere to write evidence"
fi
mkdir -p "${EVIDENCE_DIR}"

# Quantities to integers: cpu in millicores, memory in bytes.
cpu_m() {
  case "$1" in
    *m) echo "${1%m}" ;;
    *) awk -v v="$1" 'BEGIN { printf "%d", v * 1000 }' ;;
  esac
}
mem_b() {
  awk -v v="$1" 'BEGIN {
    n = v + 0; s = v; sub(/^[0-9.]+/, "", s)
    split("Ki 1024 Mi 1048576 Gi 1073741824 Ti 1099511627776 k 1000 M 1000000 G 1000000000 T 1000000000000", t, " ")
    for (i = 1; i < 12; i += 2) if (t[i] == s) n *= t[i + 1]
    printf "%d", n }'
}

# running_pods <component>: JSON array of {name, uid, cpu, mem, vpa} for live, non-terminating pods
running_pods() {
  kctl get pods -l "${INST},app.kubernetes.io/component=$1" -o json | jq -c '[.items[]
    | select(.metadata.deletionTimestamp == null and .status.phase == "Running")
    | {name: .metadata.name, uid: .metadata.uid,
       cpu: .spec.containers[0].resources.requests.cpu, mem: .spec.containers[0].resources.requests.memory,
       vpa: (.metadata.annotations["vpaUpdates"] // "")}]'
}
chart_request() { # chart_request <component> cpu|memory
  kctl get deploy "${RELEASE}-$1" -o jsonpath="{.spec.template.spec.containers[0].resources.requests.$2}"
}
evicted_by_vpa() { # evicted_by_vpa <component>: count of EvictedByVPA events for the workload's pods
  kctl get events --field-selector reason=EvictedByVPA -o json \
    | jq --arg p "${RELEASE}-$1-" '[.items[] | select(.involvedObject.name | startswith($p))] | length'
}
rec() { # rec <component> <jq path under the first container recommendation>
  kctl get vpa "${RELEASE}-$1" -o json | jq -r ".status.recommendation.containerRecommendations[0].$2 // empty"
}
within_bounds() { # within_bounds <component> <cpu request> <memory request>
  local c=$1 cpu mem lc uc lm um
  cpu=$(cpu_m "$2"); mem=$(mem_b "$3")
  lc=$(cpu_m "$(rec "$c" lowerBound.cpu)"); uc=$(cpu_m "$(rec "$c" upperBound.cpu)")
  lm=$(mem_b "$(rec "$c" lowerBound.memory)"); um=$(mem_b "$(rec "$c" upperBound.memory)")
  [ "$cpu" -ge "$lc" ] && [ "$cpu" -le "$uc" ] && [ "$mem" -ge "$lm" ] && [ "$mem" -le "$um" ]
}
wait_until() { # wait_until <timeout s> <description> <function...>
  local timeout=$1 what=$2 end
  shift 2
  end=$((SECONDS + timeout))
  until "$@"; do
    [ "${SECONDS}" -lt "${end}" ] || fail "timed out after ${timeout}s waiting for: ${what}"
    sleep 3
  done
}

COMPONENTS="observe initial recreate"
mode_of() { case "$1" in observe) echo Off ;; initial) echo Initial ;; recreate) echo Recreate ;; esac; }

echo "==> Each VPA has the expected updateMode and target"
for c in ${COMPONENTS}; do
  vpa=$(kctl get vpa "${RELEASE}-$c" -o json 2>/dev/null) || fail "VerticalPodAutoscaler ${NS}/${RELEASE}-$c not found"
  got=$(jq -r '.spec.updatePolicy.updateMode // "Auto"' <<< "${vpa}")
  [ "${got}" = "$(mode_of "$c")" ] || fail "VPA ${RELEASE}-$c has updateMode ${got}, expected $(mode_of "$c")"
  [ "$(jq -r '.spec.targetRef.name' <<< "${vpa}")" = "${RELEASE}-$c" ] || fail "VPA ${RELEASE}-$c does not target Deployment ${RELEASE}-$c"
  pass "VPA ${RELEASE}-$c: updateMode $(mode_of "$c")"
done

echo "==> Every VPA has a recommendation that differs from the chart requests"
rec_ready() {
  local c
  for c in ${COMPONENTS}; do
    [ -n "$(rec "$c" target.cpu)" ] && [ -n "$(rec "$c" target.memory)" ] \
      && [ -n "$(rec "$c" lowerBound.cpu)" ] && [ -n "$(rec "$c" upperBound.cpu)" ] || return 1
  done
}
wait_until "${REC_TIMEOUT_S}" "a VPA recommendation for every workload" rec_ready
for c in ${COMPONENTS}; do
  req_cpu=$(cpu_m "$(chart_request "$c" cpu)"); req_mem=$(mem_b "$(chart_request "$c" memory)")
  low_cpu=$(cpu_m "$(rec "$c" lowerBound.cpu)"); low_mem=$(mem_b "$(rec "$c" lowerBound.memory)")
  [ "${req_cpu}" -lt "${low_cpu}" ] && [ "${req_mem}" -lt "${low_mem}" ] \
    || fail "$c: chart requests (${req_cpu}m, ${req_mem}B) are not below the recommended lower bound (${low_cpu}m, ${low_mem}B); the probe could not tell an updated pod from an untouched one"
  pass "$c: target cpu $(rec "$c" target.cpu), memory $(rec "$c" target.memory); chart request ${req_cpu}m, ${req_mem}B"
done
for c in ${COMPONENTS}; do
  kctl get vpa "${RELEASE}-$c" -o json | jq '.status' > "${EVIDENCE_DIR}/vpa-$c-status.json"
done

echo "==> Recreate: the updater evicts pods and the replacements carry the recommendation"
recreate_done() {
  [ "$(evicted_by_vpa recreate)" -ge 1 ] || return 1
  local pods
  pods=$(running_pods recreate)
  [ "$(jq length <<< "${pods}")" -ge 2 ] || return 1
  # Every pod must carry the VPA annotation and requests inside the recommended range.
  jq -e 'all(.[]; .vpa != "")' <<< "${pods}" >/dev/null || return 1
  while IFS=' ' read -r cpu mem; do
    within_bounds recreate "${cpu}" "${mem}" || return 1
  done < <(jq -r '.[] | "\(.cpu) \(.mem)"' <<< "${pods}")
}
wait_until "${EVICT_TIMEOUT_S}" "the updater to evict recreate pods and replacements to carry the recommendation" recreate_done
running_pods recreate > "${EVIDENCE_DIR}/recreate-pods.json"
pass "recreate: $(evicted_by_vpa recreate) EvictedByVPA event(s); $(jq length "${EVIDENCE_DIR}/recreate-pods.json") pod(s) hold recommended requests"

echo "==> Off and Initial: no pod is changed or evicted for ${HOLD_S}s with a recommendation present"
OFF_BEFORE=$(running_pods observe); INIT_BEFORE=$(running_pods initial)
[ "$(jq length <<< "${OFF_BEFORE}")" -ge 2 ] || fail "observe: fewer than 2 running pods before the hold"
[ "$(jq length <<< "${INIT_BEFORE}")" -ge 2 ] || fail "initial: fewer than 2 running pods before the hold"
sleep "${HOLD_S}"
OFF_AFTER=$(running_pods observe); INIT_AFTER=$(running_pods initial)
for c in observe initial; do
  case "$c" in observe) b=${OFF_BEFORE}; a=${OFF_AFTER} ;; *) b=${INIT_BEFORE}; a=${INIT_AFTER} ;; esac
  [ "$(jq -S -c 'map(.uid) | sort' <<< "$b")" = "$(jq -S -c 'map(.uid) | sort' <<< "$a")" ] \
    || fail "$c (mode $(mode_of "$c")): pods changed during the hold: before $(jq -c 'map(.uid)' <<< "$b"), after $(jq -c 'map(.uid)' <<< "$a")"
  jq -e --arg c "$(chart_request "$c" cpu)" --arg m "$(chart_request "$c" memory)" 'all(.[]; .cpu == $c and .mem == $m and .vpa == "")' <<< "$a" >/dev/null \
    || fail "$c (mode $(mode_of "$c")): a running pod request was changed: $(jq -c . <<< "$a")"
  [ "$(evicted_by_vpa "$c")" = "0" ] || fail "$c (mode $(mode_of "$c")): the updater evicted a pod"
done
pass "observe (Off): recommendation present, pods and requests untouched"
pass "initial (Initial): running pods kept with their original requests"

echo "==> Initial: a replacement pod gets the recommended requests"
VICTIM=$(jq -r 'sort_by(.name)[0].name' <<< "${INIT_AFTER}")
KEPT_UIDS=$(jq -c --arg v "${VICTIM}" '[.[] | select(.name != $v) | .uid]' <<< "${INIT_AFTER}")
kctl delete pod "${VICTIM}" --wait=false >/dev/null || fail "cannot delete pod ${VICTIM}"
replaced() {
  local pods
  pods=$(running_pods initial)
  # The deleted pod is gone, one new pod holds the recommendation, the kept pods are unchanged.
  jq -e --argjson kept "${KEPT_UIDS}" --arg v "${VICTIM}" '
    (map(select(.name == $v)) | length) == 0
    and ([.[] | select(.uid as $u | $kept | index($u) | not)] | length) >= 1
    and ([.[] | select(.uid as $u | $kept | index($u))] | all(.vpa == ""))
    and ([.[] | select(.uid as $u | $kept | index($u) | not)] | all(.vpa != ""))' <<< "${pods}" >/dev/null || return 1
  while IFS=' ' read -r cpu mem; do
    within_bounds initial "${cpu}" "${mem}" || return 1
  done < <(jq -r --argjson kept "${KEPT_UIDS}" '.[] | select(.uid as $u | $kept | index($u) | not) | "\(.cpu) \(.mem)"' <<< "${pods}")
}
wait_until "${REPLACE_TIMEOUT_S}" "the replacement for ${VICTIM} to carry the recommended requests" replaced
running_pods initial > "${EVIDENCE_DIR}/initial-pods.json"
pass "initial: the replacement for ${VICTIM} carries the recommended requests; the other pod keeps its original requests"
[ "$(evicted_by_vpa initial)" = "0" ] || fail "initial (mode Initial): the updater evicted a pod"

echo "ASSERTION_DEPTH: L3"
pass "VPA update modes behave as documented: Off observes, Initial sets requests on new pods only, Recreate evicts"
echo "Evidence: ${EVIDENCE_DIR}"
