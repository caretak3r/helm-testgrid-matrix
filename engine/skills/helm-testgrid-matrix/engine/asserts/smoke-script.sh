#!/usr/bin/env bash
# DEPTH: dynamic
# Assert: invoke a consumer-owned script. Contract:
#   - script receives RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR, ASSERT_NAME via env
#   - REPORT_DIR and ARTIFACTS_DIR identify this invocation's evidence directories
#   - exit 0 = PASS, non-zero = FAIL
#   - script MAY print `ASSERTION_DEPTH: L0|L1|L2|L3` to declare the depth it actually proved
#   - stdout+stderr captured by run-scenario.sh
set -euo pipefail

SCENARIO="$1"; IDX="$2"
SPATH=$(yq ".asserts[$IDX].path" "$SCENARIO")

# Resolve relative to PROJECT_DIR.
case "$SPATH" in
  /*) abs="$SPATH" ;;
  *)  abs="${PROJECT_DIR:-$PWD}/$SPATH" ;;
esac

[ -f "$abs" ] || { echo "ERROR: smoke script not found: $abs" >&2; exit 1; }
[ -x "$abs" ] || { echo "ERROR: smoke script not executable: $abs" >&2; exit 1; }

echo "exec: $SPATH (RELEASE=$RELEASE NAMESPACE=$NAMESPACE)"
exec "$abs"
