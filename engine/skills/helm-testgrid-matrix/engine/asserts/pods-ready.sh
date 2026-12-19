#!/usr/bin/env bash
# DEPTH: L2
# Assert: all release-scoped pods reach condition=Ready within timeout.
# Uses wait_with_backoff from the shared helper library, honoring retries.
# An explicit selector takes precedence over release discovery.
# Returns {status: PASS|FAIL, detail} via exit code + stdout.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

SCENARIO="$1"; IDX="$2"
NS=$(yq      ".asserts[$IDX].namespace" "$SCENARIO")
SEL=$(yq     ".asserts[$IDX].selector // \"\"" "$SCENARIO")
TIMEOUT=$(yq ".asserts[$IDX].timeout  // \"5m\"" "$SCENARIO")
RETRIES=$(yq ".asserts[$IDX].retries  // \"\"" "$SCENARIO")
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

# The shortest backoff is one second. With retries omitted, let the timeout
# stop the loop. An explicit zero still gives exactly one attempt.
timeout_sec=300
if [[ "$TIMEOUT" =~ ^([0-9]+)([smh]?)$ ]]; then
  timeout_sec=$((10#${BASH_REMATCH[1]}))
  case "${BASH_REMATCH[2]}" in
    m) timeout_sec=$((timeout_sec * 60)) ;;
    h) timeout_sec=$((timeout_sec * 3600)) ;;
  esac
fi
RETRIES=${RETRIES:-$timeout_sec}

echo "Checking for release-scoped pods in ns/$NS${SEL:+ (selector=$SEL)}..."
pod_count=0
# shellcheck disable=SC2329  # Called by wait_with_backoff.
probe_pods() {
  local pns s
  # An operator may create its pods after preinstall. Discover them within
  # the readiness budget, then keep probing the same scoped selectors.
  if [ "$pod_count" -eq 0 ]; then
    if [ "$explicit_sel" -eq 1 ]; then
      PAIRS=$(printf '%s\t%s' "$NS" "$SEL")
    else
      # wait_with_backoff silences probe stderr. Keep selector diagnostics
      # on the original stderr and stop immediately on an ownership error.
      PAIRS=$(release_pod_selectors "$NS" 2>&3) || {
        if [ "$?" -eq 2 ]; then
          echo "ASSERTION_RESULT: FAIL"
          exit 1
        fi
        return 1
      }
      SEL=$(while IFS=$'\t' read -r pns s; do printf '%s in ns/%s\n' "$s" "$pns"; done <<< "$PAIRS")
    fi
    pod_count=$(while IFS=$'\t' read -r pns s; do
      kubectl "${kubectl_args[@]}" get pods -n "$pns" -l "$s" -o name || exit 1
    done <<< "$PAIRS" | wc -l | tr -d ' ') || { pod_count=0; return 1; }
    [ "$pod_count" -gt 0 ] || return 1
    echo "  Found $pod_count release-scoped pod(s) (selector=${SEL//$'\n'/ | })"
  fi
  CTS_PROBE_SELECTOR="$PAIRS" bash "$SCRIPT_DIR/lib/probe-pods-ready.sh"
}

show_pods() {
  local pns s
  while IFS=$'\t' read -r pns s; do "$@" -n "$pns" -l "$s" 2>/dev/null || true; done <<< "$PAIRS"
}

if wait_with_backoff "$RETRIES" "$timeout_sec" -- probe_pods 3>&2; then
  echo "PASS: pods Ready in ns/$NS (selector=${SEL//$'\n'/ | })"
  show_pods kubectl "${kubectl_args[@]}" -n "$NS" get pods
  exit 0
fi

if [ "$pod_count" -eq 0 ]; then
  if [ "$explicit_sel" -eq 1 ]; then
    echo "FAIL: no matching pods found in ns/$NS with selector '$SEL' — 0 release pods exist" >&2
  else
    echo "FAIL: 0 release pods exist in ns/$NS" >&2
  fi
  exit 1
fi

echo "FAIL: pods not Ready in ns/$NS within timeout (selector=${SEL//$'\n'/ | })" >&2
show_pods kubectl "${kubectl_args[@]}" -n "$NS" get pods
show_pods kubectl "${kubectl_args[@]}" -n "$NS" describe pods | tail -n 50
exit 1
