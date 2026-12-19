#!/usr/bin/env bash
# Benchmark all completed scenario YAMLs sequentially on fresh kind clusters.
# Captures wall-clock time, peak memory, status (PASS/FAIL), and artifacts path.
# Appends one row per scenario to reports/benchmarks/results.csv.
#
# Usage:
#   benchmark-scenarios.sh [OPTIONS]
#
# Options:
#   --help             Show usage banner and exit
#   --scenarios-dir    Override scenario discovery directory
#                      (default: examples/sample-product-chart/chart-test/scenarios/)
#   --output-csv       Override output CSV path
#                      (default: reports/benchmarks/results.csv)
#   --limit N          Only benchmark the first N scenarios (for testing)
#
# Environment:
#   SCENARIOS_DIR      Override scenario discovery directory
#   OUTPUT_CSV         Override output CSV path
#   LIMIT              Only benchmark the first N scenarios
#
# CSV headers: timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path
set -euo pipefail

# ---- Usage banner ----
usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Benchmark all scenario YAMLs sequentially on fresh kind clusters.
Captures wall-clock time, peak memory, status, and artifacts path.
Appends one row per scenario to reports/benchmarks/results.csv.

Options:
  --help             Show this usage banner and exit
  --scenarios-dir    Override scenario discovery directory
  --output-csv       Override output CSV path
  --limit N          Only benchmark the first N scenarios (for testing)

CSV headers: timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path
EOF
  exit 0
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage
fi

# ---- Bash version preflight ----
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
  echo "ERROR: bash >= 4 required (running ${BASH_VERSION:-unknown})." >&2
  echo "       Install modern bash: brew install bash" >&2
  echo "       Then re-run with: /opt/homebrew/bin/bash $0 $*" >&2
  exit 1
fi

# ---- Resolve paths ----
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$ENGINE_DIR/.." && pwd)"

# Shared cluster-name guard and run-id slug helper
. "$SCRIPT_DIR/lib/prefix-check.sh"
. "$SCRIPT_DIR/lib/result-emit.sh"

DEFAULT_SCENARIOS_DIR="$ROOT_DIR/examples/sample-product-chart/chart-test/scenarios"
DEFAULT_OUTPUT_CSV="$ROOT_DIR/reports/benchmarks/results.csv"

SCENARIOS_DIR="${SCENARIOS_DIR:-$DEFAULT_SCENARIOS_DIR}"
OUTPUT_CSV="${OUTPUT_CSV:-$DEFAULT_OUTPUT_CSV}"
LIMIT="${LIMIT:-0}"  # 0 = no limit

# Parse optional flags (override env vars)
while [ $# -gt 0 ]; do
  case "$1" in
    --scenarios-dir) SCENARIOS_DIR="$2"; shift 2 ;;
    --output-csv)    OUTPUT_CSV="$2"; shift 2 ;;
    --limit)         LIMIT="$2"; shift 2 ;;
    *) echo "ERROR: unknown option: $1" >&2; usage ;;
  esac
done

# ---- Validate required tools ----
for cmd in yq jq kubectl helm kind docker date; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: required tool not found: $cmd" >&2; exit 1; }
done

# Peak-memory flag for /usr/bin/time: BSD (macOS) -l, GNU -v
if /usr/bin/time -l true >/dev/null 2>&1; then
  _TIME_FLAG="-l"; _TIME_FLAVOR="bsd"
elif /usr/bin/time -v true >/dev/null 2>&1; then
  _TIME_FLAG="-v"; _TIME_FLAVOR="gnu"
else
  echo "ERROR: /usr/bin/time supports neither -l (BSD) nor -v (GNU); cannot capture peak memory" >&2
  exit 1
fi

# ---- Validate scenario directory ----
if [ ! -d "$SCENARIOS_DIR" ]; then
  echo "ERROR: scenarios directory not found: $SCENARIOS_DIR" >&2
  exit 1
fi

# ---- Discover scenario YAMLs ----
mapfile -t SCENARIO_FILES < <(find "$SCENARIOS_DIR" -name '*.yaml' -type f | sort)
SCENARIO_COUNT="${#SCENARIO_FILES[@]}"

if [ "$SCENARIO_COUNT" -eq 0 ]; then
  echo "ERROR: no scenario YAML files found in $SCENARIOS_DIR" >&2
  exit 1
fi

# Apply limit if set
if [ "$LIMIT" -gt 0 ] && [ "$LIMIT" -lt "$SCENARIO_COUNT" ]; then
  SCENARIO_FILES=("${SCENARIO_FILES[@]:0:$LIMIT}")
  SCENARIO_COUNT="$LIMIT"
fi

echo "==> Discovered $SCENARIO_COUNT scenario(s) in $SCENARIOS_DIR"

# ---- Ensure output directory exists ----
OUTPUT_DIR="$(dirname "$OUTPUT_CSV")"
mkdir -p "$OUTPUT_DIR"

# ---- Write CSV header if file is empty or does not exist ----
if [ ! -s "$OUTPUT_CSV" ]; then
  echo "timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path" > "$OUTPUT_CSV"
fi

# ---- Stale clusters: detect only; another invocation may still own them ----
_stale=$(kind get clusters 2>/dev/null | grep '^helm-testgrid-matrix-bench-' || true)
[ -z "$_stale" ] || {
  echo "WARN: stale bench clusters detected (not touching them):" >&2
  echo "$_stale" | sed 's/^/      /' >&2
  echo "      Clean up with: engine/scripts/orphan-audit.sh --fix" >&2
}

# ---- Benchmark each scenario ----
PASS_COUNT=0
FAIL_COUNT=0
INDEX=0

_BENCH_SLUG="$(cts_run_id_slug "$(date +%Y%m%d-%H%M%S)-$$")"
_BENCH_SLUG="${_BENCH_SLUG: -17}"; _BENCH_SLUG="${_BENCH_SLUG#-}"
# 21 (prefix) + 6 (bench-) + ≤17 (slug) + 1 + ≤3 (index) + 14
# (-control-plane) ≤ 62 — within the 63-char hostname budget.
_BENCH_CREATED=()  # exact cluster names created by THIS invocation

# Delete ONLY the clusters this invocation recorded. Never pattern-match:
# a concurrent benchmark's or a developer's clusters must survive this run.
_cleanup_bench_created() {
  for leftover in "${_BENCH_CREATED[@]-}"; do
    [ -n "$leftover" ] || continue
    if kind get clusters 2>/dev/null | grep -qx "$leftover"; then
      echo "==> Removing this invocation's leftover cluster: $leftover" >&2
      kind delete cluster --name "$leftover" 2>/dev/null || true
    fi
  done
}

# Trap for cleanup on interrupt
_bench_interrupted=0
# shellcheck disable=SC2329  # invoked via trap below
cleanup_on_interrupt() {
  echo "" >&2
  echo "==> SIGINT/SIGTERM received — cleaning up this invocation's benchmark clusters" >&2
  _bench_interrupted=1
  _cleanup_bench_created
  exit 1
}
trap cleanup_on_interrupt INT TERM

cleanup_bench_cluster() {
  local cluster_name="$1"
  echo "==> Ensuring cluster $cluster_name is cleaned up..."
  # Force teardown regardless of KEEP_CLUSTER state.  cluster-down.sh is idempotent.
  PROVIDER=kind CLUSTER_NAME="$cluster_name" bash "$SCRIPT_DIR/cluster-down.sh" 2>/dev/null || true
  # Double-check: if kind still lists it, force delete
  if kind get clusters 2>/dev/null | grep -qx "$cluster_name"; then
    echo "==> Force-deleting stuck cluster: $cluster_name"
    kind delete cluster --name "$cluster_name" 2>/dev/null || true
  fi
}

# Parse peak memory (bytes) from /usr/bin/time output.
# BSD -l reports bytes; GNU -v reports kbytes.
parse_peak_memory_bytes() {
  local time_log="$1"
  local bytes
  if [ "${_TIME_FLAVOR:-}" = "gnu" ]; then
    bytes=$(grep 'Maximum resident set size (kbytes):' "$time_log" 2>/dev/null | awk '{print $NF}' || echo "0")
  else
    bytes=$(grep 'maximum resident set size' "$time_log" 2>/dev/null | awk '{print $1}' || echo "0")
  fi
  # Strip any non-digit characters and convert to number
  bytes=$(echo "$bytes" | tr -cd '0-9')
  if [ -z "$bytes" ] || [ "$bytes" = "0" ]; then
    echo "0"
  elif [ "${_TIME_FLAVOR:-}" = "gnu" ]; then
    echo $((bytes * 1024))
  else
    echo "$bytes"
  fi
}

for SCENARIO_FILE in "${SCENARIO_FILES[@]}"; do
  INDEX=$((INDEX + 1))
  SCENARIO_FILENAME="$(basename "$SCENARIO_FILE")"

  # Read scenario ID from YAML
  SCEN_ID=$(yq '.id' "$SCENARIO_FILE" 2>/dev/null || echo "unknown-${INDEX}")
  if [ -z "$SCEN_ID" ] || [ "$SCEN_ID" = "null" ]; then
    SCEN_ID="unknown-${INDEX}"
  fi

  # Invocation-scoped name: concurrent benchmarks never collide
  CLUSTER_NAME="helm-testgrid-matrix-bench-${_BENCH_SLUG}-${INDEX}"
  cts_check_cluster_name "$CLUSTER_NAME" || exit 1
  _BENCH_CREATED+=("$CLUSTER_NAME")   # record BEFORE creating (crash-safe)

  echo ""
  echo "============================================================"
  echo "==> Benchmark [$INDEX/$SCENARIO_COUNT]: $SCEN_ID ($SCENARIO_FILENAME)"
  echo "==> Cluster: $CLUSTER_NAME"
  echo "============================================================"

  # Record start timestamp (ISO 8601 UTC)
  TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # Use python3 for sub-second precision (macOS date lacks %N)
  START_TS=$(python3 -c 'import time; print(time.monotonic())')

  # Run the scenario under /usr/bin/time for peak-memory capture.
  # -o writes resource usage to TIME_LOG; child stdout+stderr go to SCENARIO_LOG.
  TIME_LOG=$(mktemp)
  SCENARIO_LOG=$(mktemp)

  RUN_EXIT=0
  /usr/bin/time "$_TIME_FLAG" -o "$TIME_LOG" \
    env CLUSTER_NAME="$CLUSTER_NAME" \
        PROVIDER=kind \
        KEEP_CLUSTER=0 \
        KEEP_ON_FAILURE=0 \
        bash "$SCRIPT_DIR/run-scenario.sh" "$SCENARIO_FILE" \
    > "$SCENARIO_LOG" 2>&1 || RUN_EXIT=$?

  DURATION=$(python3 -c 'import sys, time; print("%.1f" % (time.monotonic() - float(sys.argv[1])))' "$START_TS")

  # Parse peak memory from /usr/bin/time output
  PEAK_MEMORY_BYTES=$(parse_peak_memory_bytes "$TIME_LOG")
  if [ "$PEAK_MEMORY_BYTES" -gt 0 ]; then
    PEAK_MEMORY_MB=$((PEAK_MEMORY_BYTES / 1024 / 1024))
  else
    PEAK_MEMORY_MB=0
  fi

  # Find report directory from scenario log
  ARTIFACTS_PATH=""
  if [ -f "$SCENARIO_LOG" ]; then
    ARTIFACTS_PATH=$(grep -E '^==> Report dir:' "$SCENARIO_LOG" 2>/dev/null | head -1 | sed 's/^==> Report dir: //' || echo "")
  fi

  # Status comes from result.yaml evidence only, never from the exit code
  STATUS="FAIL"
  if [ -n "$ARTIFACTS_PATH" ] && [ -f "$ARTIFACTS_PATH/result.yaml" ]; then
    RESULT_STATUS=$(yq '.status' "$ARTIFACTS_PATH/result.yaml" 2>/dev/null) || RESULT_STATUS=""
    if [ -n "$RESULT_STATUS" ] && [ "$RESULT_STATUS" != "null" ]; then
      STATUS="$RESULT_STATUS"
      # Benchmarks time the entire invocation, including teardown. Store the
      # CSV measurement without changing the runner's timestamps or verdict.
      if [ "$STATUS" != AUTHORED ] && _result_validate_status "$STATUS"; then
        RESULT_DURATION="$DURATION" _result_write "$ARTIFACTS_PATH/result.yaml" \
          '.duration_s = env(RESULT_DURATION)' "$ARTIFACTS_PATH/result.yaml" \
          || echo "WARN: cannot record duration_s for '$SCEN_ID'" >&2
      fi
    fi
  else
    echo "==> WARN: no result.yaml evidence for '$SCEN_ID' (exit=$RUN_EXIT) — recording FAIL" >&2
  fi

  # Fallback: if we couldn't determine artifacts path
  if [ -z "$ARTIFACTS_PATH" ]; then
    ARTIFACTS_PATH="N/A"
  fi

  # Append row to CSV. Fields go in as argv: scenario-derived strings never
  # become Python source.
  python3 -c '
import csv, sys
w = csv.writer(sys.stdout, quoting=csv.QUOTE_MINIMAL)
w.writerow(sys.argv[1:7])
' "$TIMESTAMP" "$SCEN_ID" "$STATUS" "$DURATION" "$PEAK_MEMORY_MB" "$ARTIFACTS_PATH" >> "$OUTPUT_CSV"

  # Track counts
  if [ "$STATUS" = "PASS" ]; then
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
  echo "==> RESULT: $STATUS | duration=${DURATION}s | memory=${PEAK_MEMORY_MB}MB | artifacts=${ARTIFACTS_PATH}"

  # Ensure cluster is cleaned up before next scenario
  cleanup_bench_cluster "$CLUSTER_NAME"

  # Clean up temp files
  rm -f "$TIME_LOG" "$SCENARIO_LOG"

  # Safety check: if interrupted during this iteration, stop
  if [ "${_bench_interrupted:-0}" = "1" ]; then
    break
  fi
done

# ---- Summary ----
echo ""
echo "============================================================"
echo "==> Benchmark complete: $SCENARIO_COUNT scenario(s)"
echo "==>   PASS: $PASS_COUNT"
echo "==>   FAIL: $FAIL_COUNT"
echo "==>   CSV:  $OUTPUT_CSV"
echo "============================================================"

# ---- Final cleanup: remove any cluster this invocation left behind ----
echo "==> Final cluster cleanup..."
_cleanup_bench_created

# Verify no helm-testgrid-matrix-* containers remain (warn but don't fail)
BENCH_CONTAINERS=$(docker ps -a --format '{{.Names}}' 2>/dev/null | grep '^helm-testgrid-matrix-' || true)
if [ -n "$BENCH_CONTAINERS" ]; then
  echo "WARN: leftover helm-testgrid-matrix-* containers found:" >&2
  echo "$BENCH_CONTAINERS" >&2
fi

exit 0
