#!/usr/bin/env bash
# DEPTH: L2
# Assert: all release-scoped pods reach condition=Ready within timeout.
# Uses wait_with_backoff from the shared helper library, honoring retries.
# Release-scoped via app.kubernetes.io/instance label; falls back to
# an explicit selector from the scenario config.
# Returns {status: PASS|FAIL, detail} via exit code + stdout.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

SCENARIO="$1"; IDX="$2"
NS=$(yq      ".asserts[$IDX].namespace" "$SCENARIO")
SEL=$(yq     ".asserts[$IDX].selector // \"\"" "$SCENARIO")
TIMEOUT=$(yq ".asserts[$IDX].timeout  // \"5m\"" "$SCENARIO")
RETRIES=$(yq ".asserts[$IDX].retries  // \"0\"" "$SCENARIO")
RELEASE="${RELEASE:-$(yq '.product.release' "$SCENARIO")}"

kubectl_args=()
if [ -n "${KUBE_CONTEXT:-}" ]; then
  kubectl_args+=(--context "$KUBE_CONTEXT")
fi

# Explicit scenario selector wins. Otherwise release_pod_selectors picks the
# "<namespace><TAB><selector>" pairs that find the release pods (instance
# label, then workload matchLabels). PAIRS holds one pair per line; SEL is
# the text shown in messages.
explicit_sel=1
if [ -z "$SEL" ] || [ "$SEL" = "null" ]; then
  explicit_sel=0
  SEL=""
fi

# Convert timeout from Go-style (e.g. "5m") to seconds for wait_with_backoff
timeout_sec=300  # default 5 minutes
case "$TIMEOUT" in
  *s) timeout_sec="${TIMEOUT%s}";;
  *m) timeout_sec=$((${TIMEOUT%m} * 60));;
  *h) timeout_sec=$((${TIMEOUT%h} * 3600));;
  *)   timeout_sec="$TIMEOUT";;  # assume raw seconds
esac

# Validate timeout_sec is numeric
case "$timeout_sec" in
  ''|*[!0-9]*) timeout_sec=300;;
esac

# Check that release pods EXIST before checking readiness.
# This prevents vacuous PASS when zero release pods exist
# (kubectl wait --all returns success on empty set).
if [ "$explicit_sel" -eq 1 ]; then
  echo "Checking for release-scoped pods in ns/$NS (selector=$SEL)..."
  pod_count=$(kubectl "${kubectl_args[@]}" get pods -n "$NS" -l "$SEL" -o name 2>/dev/null | wc -l | tr -d ' ')
  if [ "$pod_count" -eq 0 ]; then
    echo "FAIL: no matching pods found in ns/$NS with selector '$SEL' — 0 release pods exist" >&2
    exit 1
  fi
  PAIRS=$(printf '%s\t%s' "$NS" "$SEL")
else
  echo "Checking for release-scoped pods in ns/$NS..."
  rc=0
  PAIRS=$(release_pod_selectors "$NS") || rc=$?
  if [ "$rc" -eq 2 ]; then
    echo "ASSERTION_RESULT: FAIL"
    exit 1
  elif [ "$rc" -ne 0 ]; then
    echo "FAIL: 0 release pods exist in ns/$NS" >&2
    exit 1
  fi
  pod_count=$(while IFS=$'\t' read -r pns s; do kubectl "${kubectl_args[@]}" get pods -n "$pns" -l "$s" -o name 2>/dev/null; done <<< "$PAIRS" | wc -l | tr -d ' ')
  SEL=$(while IFS=$'\t' read -r pns s; do printf '%s in ns/%s\n' "$s" "$pns"; done <<< "$PAIRS")
fi
echo "  Found $pod_count release-scoped pod(s) (selector=${SEL//$'\n'/ | })"

show_pods() {
  local pns s
  while IFS=$'\t' read -r pns s; do "$@" -n "$pns" -l "$s" 2>/dev/null || true; done <<< "$PAIRS"
}

# Use wait_with_backoff for retry logic with the shared helper. Scenario-derived
# values flow to the static probe as environment data, never as shell text.
export CTS_PROBE_SELECTOR="$PAIRS"
if wait_with_backoff "$RETRIES" "$timeout_sec" -- bash "$SCRIPT_DIR/lib/probe-pods-ready.sh"; then
  echo "PASS: pods Ready in ns/$NS (selector=${SEL//$'\n'/ | })"
  show_pods kubectl "${kubectl_args[@]}" -n "$NS" get pods
  exit 0
fi

echo "FAIL: pods not Ready in ns/$NS within timeout (selector=${SEL//$'\n'/ | })" >&2
show_pods kubectl "${kubectl_args[@]}" -n "$NS" get pods
show_pods kubectl "${kubectl_args[@]}" -n "$NS" describe pods | tail -n 50
exit 1
