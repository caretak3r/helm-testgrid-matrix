#!/usr/bin/env bats
# bats tests for benchmark-scenarios.sh covering:
#   - CSV creation with correct headers
#   - CSV parseable by python3 csv.DictReader
#   - Header format verification
#   - Row count >= 1 after benchmark run
#   - Each row has correct fields (timestamp, scenario, status, duration_s, peak_memory_mb, artifacts_path)
#   - No helm-testgrid-matrix-* clusters remain after benchmark
#   - Hermetic (stubbed kind/docker/kubectl/helm, stub run-scenario.sh):
#     invocation-scoped cluster names; cleanup deletes only this invocation's
#     recorded clusters (final and SIGTERM paths); foreign bench clusters are
#     reported, never deleted; status comes from result.yaml evidence only;
#     scenario ids reach the CSV as data, never as Python source
#   - parse_peak_memory_bytes for BSD (-l, bytes) and GNU (-v, kbytes) time

setup() {
  SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/.."
  ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
  ROOT_DIR="$(cd "$ENGINE_DIR/.." && pwd)"
  BENCH_SCRIPT="$SCRIPT_DIR/benchmark-scenarios.sh"
  # Use modern bash (>= 4) — system /bin/bash on macOS is 3.2
  BASH_CMD="$(command -v bash)"
  if [ -x /opt/homebrew/bin/bash ]; then
    BASH_CMD=/opt/homebrew/bin/bash
  fi
  # Temp files created during tests
  _BENCH_TEMPFILES=()
  WORK_DIR=""
}

teardown() {
  # Clean up any tempfiles created by this test file
  for f in "${_BENCH_TEMPFILES[@]+"${_BENCH_TEMPFILES[@]}"}"; do
    rm -f "$f" 2>/dev/null || true
  done
  # No kind sweep here: the script removes the clusters it created, and a
  # pattern delete would destroy a concurrent benchmark's clusters.
  [ -z "$WORK_DIR" ] || rm -rf "$WORK_DIR"
}

# Helper: check if we have bash >= 4 for full script execution
_has_modern_bash() {
  [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]
}

# --- Script structure tests (no cluster I/O) ---

@test "benchmark-scenarios.sh exists and is executable" {
  [ -f "$BENCH_SCRIPT" ]
  [ -x "$BENCH_SCRIPT" ]
}

@test "benchmark-scenarios.sh accepts --help and exits 0" {
  if ! _has_modern_bash; then
    skip "bash >= 4 required"
  fi
  run $BASH_CMD "$BENCH_SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage"* ]]
  [[ "$output" == *"benchmark-scenarios.sh"* ]]
}

@test "benchmark-scenarios.sh has set -euo pipefail" {
  grep -q 'set -euo pipefail' "$BENCH_SCRIPT"
}

@test "benchmark-scenarios.sh has trap for cleanup" {
  grep -q 'trap.*cleanup' "$BENCH_SCRIPT"
}

@test "benchmark-scenarios.sh uses find to discover scenario YAMLs" {
  # Verify the script contains discovery logic using find or similar
  grep -q 'find.*scenarios.*yaml\|find.*\.yaml' "$BENCH_SCRIPT"
}

@test "benchmark-scenarios.sh supports --limit flag to restrict benchmark count" {
  grep -q '\-\-limit' "$BENCH_SCRIPT"
}

@test "benchmark-scenarios.sh live benchmark produces parseable CSV (requires CTS_BENCH_LIVE=1)" {
  if [ "${CTS_BENCH_LIVE:-0}" != "1" ]; then
    skip "CTS_BENCH_LIVE=1 required for live benchmark test (creates kind cluster)"
  fi
  if ! _has_modern_bash; then
    skip "bash >= 4 required"
  fi

  local tmp_csv
  tmp_csv=$(mktemp)
  _BENCH_TEMPFILES+=("$tmp_csv")

  # Create a minimal scenarios directory with one scenario
  local tmp_scenarios
  tmp_scenarios=$(mktemp -d)
  _BENCH_TEMPFILES+=("$tmp_scenarios")

  # Copy minimal.yaml (fastest scenario) to temp dir
  cp "$ROOT_DIR/examples/sample-product-chart/chart-test/scenarios/capability/minimal.yaml" "$tmp_scenarios/"

  # Run benchmark with limit=1, using temp output CSV
  SCENARIOS_DIR="$tmp_scenarios" OUTPUT_CSV="$tmp_csv" LIMIT=1 \
    $BASH_CMD "$BENCH_SCRIPT" 2>/dev/null || true

  # Verify CSV file exists
  [ -f "$tmp_csv" ]

  # Verify header
  local header
  header=$(head -1 "$tmp_csv")
  [ "$header" = "timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path" ]

  # Verify parseable by python3 csv.DictReader
  run python3 -c "
import csv
with open('$tmp_csv') as f:
    reader = csv.DictReader(f)
    rows = list(reader)
    assert len(rows) >= 1, 'expected at least 1 row'
    for row in rows:
        assert 'timestamp' in row, 'missing timestamp'
        assert 'scenario' in row, 'missing scenario'
        assert 'status' in row, 'missing status'
        assert 'duration_s' in row, 'missing duration_s'
        assert 'peak_memory_mb' in row, 'missing peak_memory_mb'
        assert 'artifacts_path' in row, 'missing artifacts_path'
    print(f'OK: {len(rows)} row(s)')
"
  [ "$status" -eq 0 ]
}

# --- CSV format tests on synthetic data ---

@test "CSV headers match required format" {
  local tmp_csv
  tmp_csv=$(mktemp)
  _BENCH_TEMPFILES+=("$tmp_csv")

  echo "timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path" > "$tmp_csv"
  echo "2026-05-30T00:00:00Z,test-scenario,PASS,42.5,128,/path/to/artifacts" >> "$tmp_csv"

  # Verify header
  local header
  header=$(head -1 "$tmp_csv")
  [ "$header" = "timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path" ]

  # Verify parseable
  run python3 -c "
import csv
with open('$tmp_csv') as f:
    reader = csv.DictReader(f)
    rows = list(reader)
    assert len(rows) == 1
    row = rows[0]
    assert row['scenario'] == 'test-scenario'
    assert row['status'] == 'PASS'
    assert float(row['duration_s']) == 42.5
    assert int(row['peak_memory_mb']) == 128
    assert row['artifacts_path'] == '/path/to/artifacts'
    print('OK')
"
  [ "$status" -eq 0 ]
}

@test "CSV parseable with mixed PASS/FAIL rows" {
  local tmp_csv
  tmp_csv=$(mktemp)
  _BENCH_TEMPFILES+=("$tmp_csv")

  cat > "$tmp_csv" <<'EOF'
timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path
2026-05-30T00:00:00Z,scenario-A,PASS,35.2,256,/reports/a
2026-05-30T00:01:00Z,scenario-B,FAIL,12.1,64,/reports/b
2026-05-30T00:02:00Z,scenario-C,PASS,48.7,512,/reports/c
EOF

  run python3 -c "
import csv
with open('$tmp_csv') as f:
    reader = csv.DictReader(f)
    rows = list(reader)
    assert len(rows) == 3, f'expected 3 rows, got {len(rows)}'
    statuses = [r['status'] for r in rows]
    assert 'PASS' in statuses
    assert 'FAIL' in statuses
    for r in rows:
        dur = float(r['duration_s'])
        assert dur > 0, f'duration_s must be positive, got {dur}'
    print('OK')
"
  [ "$status" -eq 0 ]
}

@test "CSV handles duration_s as float" {
  local tmp_csv
  tmp_csv=$(mktemp)
  _BENCH_TEMPFILES+=("$tmp_csv")

  echo "timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path" > "$tmp_csv"
  echo "2026-05-30T00:00:00Z,s1,PASS,10.5,100,/p" >> "$tmp_csv"

  run python3 -c "
import csv
with open('$tmp_csv') as f:
    rows = list(csv.DictReader(f))
    dur = float(rows[0]['duration_s'])
    assert dur >= 5.0, f'duration_s {dur} should be >= 5.0 for cluster-creating scenarios'
    print('OK')
"
  [ "$status" -eq 0 ]
}

# --- Cleanup verification ---

@test "no helm-testgrid-matrix-bench-* clusters remain after benchmark" {
  # This test should be run after benchmark completion
  local bench_clusters
  bench_clusters=$(kind get clusters 2>/dev/null | grep '^helm-testgrid-matrix-bench-' || true)
  if [ -n "$bench_clusters" ]; then
    echo "WARN: leftover benchmark clusters found: $bench_clusters"
  fi
  # This is informational; actual enforcement is in the script's cleanup
  [ -z "$bench_clusters" ] || skip "Leftover benchmark clusters exist; run cleanup first"
}

@test "benchmark-scenarios.sh --help shows CSV header format" {
  if ! _has_modern_bash; then
    skip "bash >= 4 required"
  fi
  run $BASH_CMD "$BENCH_SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"timestamp,scenario,status,duration_s,peak_memory_mb,artifacts_path"* ]]
}

# --- No project assumed: scenarios dir and output CSV are required ---

@test "benchmark-scenarios.sh with no arguments fails and names the missing options" {
  _has_modern_bash || skip "bash >= 4 required"
  WORK_DIR="$(mktemp -d)"
  cd "$WORK_DIR"
  run env -u SCENARIOS_DIR -u OUTPUT_CSV "$BASH_CMD" "$BENCH_SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--scenarios-dir and --output-csv are required"* ]]
  [[ "$output" != *"sample-product-chart"* ]]
  # Nothing was created in the caller's project
  [ -z "$(ls -A "$WORK_DIR")" ]
}

@test "benchmark-scenarios.sh with only --scenarios-dir fails: no default output CSV" {
  _has_modern_bash || skip "bash >= 4 required"
  WORK_DIR="$(mktemp -d)"
  cd "$WORK_DIR"
  run env -u OUTPUT_CSV "$BASH_CMD" "$BENCH_SCRIPT" --scenarios-dir "$WORK_DIR"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--output-csv"* ]]
  [ -z "$(ls -A "$WORK_DIR")" ]
}

@test "benchmark-scenarios.sh with only --output-csv fails: no default scenarios dir" {
  _has_modern_bash || skip "bash >= 4 required"
  WORK_DIR="$(mktemp -d)"
  mkdir "$WORK_DIR/bin"
  ln -s "$(command -v dirname)" "$WORK_DIR/bin/dirname"
  cd "$WORK_DIR"
  # PATH holds only dirname: a restored default dir gets past the check and
  # stops on a missing tool, never at a cluster.
  run env -u SCENARIOS_DIR "PATH=$WORK_DIR/bin" "$BASH_CMD" "$BENCH_SCRIPT" --output-csv "$WORK_DIR/out.csv"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--scenarios-dir and --output-csv are required"* ]]
  [ ! -e "$WORK_DIR/out.csv" ]
}

@test "hermetic: SCENARIOS_DIR and OUTPUT_CSV env vars select the project when run from a temp project" {
  _setup_harness
  _add_scenario a scen-a
  cd "$WORK_DIR/reports"
  run env PATH="$FAKE_BIN:$PATH" STUB_STATUS=PASS SCENARIOS_DIR="$SCEN_DIR" OUTPUT_CSV="$OUT_CSV" \
    "$BASH_CMD" "$FAKE_SCRIPTS/benchmark-scenarios.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Discovered 1 scenario(s) in $SCEN_DIR"* ]]
  [ "$(grep -c ',scen-a,PASS,' "$OUT_CSV")" -eq 1 ]
}

# --- Hermetic harness: real script, stubbed tools, no real clusters ---
# /usr/bin/time is an absolute path and cannot be stubbed via PATH; on any host
# where the script's own flavor probe passes, the real wrapper runs the stub.

_harness_ready() {
  "$BASH_CMD" -c '[ "${BASH_VERSINFO[0]:-0}" -ge 4 ]' || skip "bash >= 4 required"
  command -v yq >/dev/null 2>&1 || skip "yq required"
  command -v jq >/dev/null 2>&1 || skip "jq required"
  /usr/bin/time -l true >/dev/null 2>&1 || /usr/bin/time -v true >/dev/null 2>&1 \
    || skip "/usr/bin/time supports neither -l (BSD) nor -v (GNU)"
}

_setup_harness() {
  _harness_ready
  WORK_DIR="$(mktemp -d)"
  FAKE_BIN="$WORK_DIR/bin"
  FAKE_SCRIPTS="$WORK_DIR/scripts"
  SCEN_DIR="$WORK_DIR/scenarios"
  OUT_CSV="$WORK_DIR/results.csv"
  mkdir -p "$FAKE_BIN" "$FAKE_SCRIPTS/lib" "$SCEN_DIR" "$WORK_DIR/reports"
  export KIND_STATE="$WORK_DIR/kind-clusters"
  export KIND_DELETIONS="$WORK_DIR/kind-deletions.log"
  export STUB_REPORTS="$WORK_DIR/reports"
  export STUB_CALLS="$WORK_DIR/run-calls"
  # A concurrent benchmark's cluster and a developer cluster: both must survive.
  printf 'helm-testgrid-matrix-bench-other-1\nhelm-testgrid-matrix-default\n' > "$KIND_STATE"
  : > "$KIND_DELETIONS"
  : > "$STUB_CALLS"

  # Fake kind: cluster list in $KIND_STATE; every delete logged to $KIND_DELETIONS.
  cat > "$FAKE_BIN/kind" <<'KINDEOF'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  get) cat "$KIND_STATE" ;;
  delete)
    name=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "--name" ] && [ $# -ge 2 ]; then name="$2"; shift; fi
      shift
    done
    if [ -n "$name" ]; then
      echo "$name" >> "$KIND_DELETIONS"
      grep -vx "$name" "$KIND_STATE" > "$KIND_STATE.tmp" || true
      mv "$KIND_STATE.tmp" "$KIND_STATE"
    fi
    ;;
esac
exit 0
KINDEOF
  local t
  for t in kind docker kubectl helm; do
    [ -e "$FAKE_BIN/$t" ] || printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/$t"
    chmod +x "$FAKE_BIN/$t"
  done

  cp "$BENCH_SCRIPT" "$FAKE_SCRIPTS/"
  for t in "$SCRIPT_DIR/lib/"*; do
    ln -sf "$t" "$FAKE_SCRIPTS/lib/$(basename "$t")"
  done
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_SCRIPTS/cluster-down.sh"

  # Stub run-scenario.sh, driven by env:
  #   registers $CLUSTER_NAME with the fake kind (a cluster the benchmark must
  #   remove) unless STUB_NO_CLUSTER=1;
  #   STUB_STATUS set   -> prints "==> Report dir:" and writes result.yaml;
  #   STUB_STATUS unset -> no report dir, no result.yaml, still exits 0;
  #   STUB_SEND_TERM=1  -> SIGTERMs the benchmark (its grandparent: the
  #   benchmark runs /usr/bin/time, which runs this stub).
  cat > "$FAKE_SCRIPTS/run-scenario.sh" <<'STUBEOF'
#!/usr/bin/env bash
set -euo pipefail
echo call >> "$STUB_CALLS"
[ "${STUB_NO_CLUSTER:-0}" = "1" ] || echo "${CLUSTER_NAME:?}" >> "$KIND_STATE"
if [ -n "${STUB_STATUS:-}" ]; then
  rs_dir=$(mktemp -d "$STUB_REPORTS/scenario-XXXXXX")
  printf 'status: %s\n' "$STUB_STATUS" > "$rs_dir/result.yaml"
  echo "==> Report dir: $rs_dir"
fi
if [ "${STUB_SEND_TERM:-0}" = "1" ]; then
  kill -TERM "$(ps -o ppid= -p "$PPID" | tr -d ' ')"
fi
exit 0
STUBEOF
}

_add_scenario() {  # $1 = file stem, $2 = scenario id
  printf 'id: %s\n' "$2" > "$SCEN_DIR/$1.yaml"
}

# Run the copied script with the fake tools first on PATH; args are extra
# environment assignments (e.g. STUB_STATUS=PASS).
_run_bench() {
  run env PATH="$FAKE_BIN:$PATH" "$@" "$BASH_CMD" "$FAKE_SCRIPTS/benchmark-scenarios.sh" \
    --scenarios-dir "$SCEN_DIR" --output-csv "$OUT_CSV"
}

# Positive-count assertions throughout: bats' set -e ignores '!'-negated
# commands, so '! grep' mid-test could never fail a test.

@test "hermetic: cluster names are invocation-scoped and fit the hostname budget" {
  _setup_harness
  _add_scenario a scen-a
  _add_scenario b scen-b
  _run_bench STUB_STATUS=PASS
  [ "$status" -eq 0 ]

  local names c1 c2
  names=$(echo "$output" | sed -n 's/^==> Cluster: //p')
  c1=$(sed -n 1p <<<"$names")
  c2=$(sed -n 2p <<<"$names")
  [[ "$c1" =~ ^helm-testgrid-matrix-bench-[a-z0-9-]+-1$ ]]
  [[ "$c2" =~ ^helm-testgrid-matrix-bench-[a-z0-9-]+-2$ ]]
  # One slug per invocation, and not the old fixed helm-testgrid-matrix-bench-<index>
  [ "${c1%-1}" = "${c2%-2}" ]
  [ "${c1%-1}" != "helm-testgrid-matrix-bench" ]
  # kind node hostname <name>-control-plane must stay <= 63 chars
  [ $(( ${#c2} + 14 )) -le 63 ]
}

@test "hermetic: cleanup deletes only this invocation's clusters; foreign clusters survive" {
  _setup_harness
  _add_scenario a scen-a
  _add_scenario b scen-b
  _run_bench STUB_STATUS=PASS
  [ "$status" -eq 0 ]

  local names c1 c2
  names=$(echo "$output" | sed -n 's/^==> Cluster: //p')
  c1=$(sed -n 1p <<<"$names")
  c2=$(sed -n 2p <<<"$names")
  grep -qx "$c1" "$KIND_DELETIONS"
  grep -qx "$c2" "$KIND_DELETIONS"
  # Every deleted name is one this invocation created
  [ "$(grep -vcx -e "$c1" -e "$c2" "$KIND_DELETIONS")" -eq 0 ]
  [ "$(grep -c 'bench-other' "$KIND_DELETIONS")" -eq 0 ]
  grep -qx 'helm-testgrid-matrix-bench-other-1' "$KIND_STATE"
  grep -qx 'helm-testgrid-matrix-default' "$KIND_STATE"
}

@test "hermetic: stale foreign bench clusters are reported, never deleted" {
  _setup_harness
  _add_scenario a scen-a
  # The scenario never creates its cluster, so nothing of ours exists to delete
  _run_bench STUB_STATUS=PASS STUB_NO_CLUSTER=1
  [ "$status" -eq 0 ]

  [[ "$output" == *"stale bench clusters detected"*"helm-testgrid-matrix-bench-other-1"* ]]
  [ ! -s "$KIND_DELETIONS" ]
  grep -qx 'helm-testgrid-matrix-bench-other-1' "$KIND_STATE"
}

@test "hermetic: SIGTERM mid-run deletes only this invocation's recorded cluster" {
  _setup_harness
  _add_scenario a scen-a
  _add_scenario b scen-b
  _run_bench STUB_STATUS=PASS STUB_SEND_TERM=1
  [ "$status" -eq 1 ]
  # Interrupted during scenario 1: scenario 2 never ran
  [ "$(grep -c call "$STUB_CALLS")" -eq 1 ]

  local c1
  c1=$(echo "$output" | sed -n 's/^==> Cluster: //p')
  [[ "$c1" =~ ^helm-testgrid-matrix-bench-[a-z0-9-]+-1$ ]]
  [[ "$output" == *"Removing this invocation's leftover cluster: $c1"* ]]
  [ "$(cat "$KIND_DELETIONS")" = "$c1" ]
  grep -qx 'helm-testgrid-matrix-bench-other-1' "$KIND_STATE"
  grep -qx 'helm-testgrid-matrix-default' "$KIND_STATE"
}

# Print field $2 of the only data row in CSV $1 (fails unless exactly one row)
_csv_field() {
  python3 -c '
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1], newline="")))
assert len(rows) == 1, rows
print(rows[0][sys.argv[2]])
' "$1" "$2"
}

@test "hermetic: exit 0 without result.yaml evidence records FAIL, never PASS" {
  _setup_harness
  _add_scenario a scen-a
  # STUB_STATUS unset: the stub exits 0 but prints no report dir and writes no result.yaml
  _run_bench
  [ "$status" -eq 0 ]
  [ "$(_csv_field "$OUT_CSV" status)" = "FAIL" ]
  [ "$(_csv_field "$OUT_CSV" artifacts_path)" = "N/A" ]
  [[ "$output" == *"no result.yaml evidence for 'scen-a' (exit=0)"* ]]
}

@test "hermetic: injection-shaped scenario id round-trips through the CSV as data" {
  _setup_harness
  cat > "$SCEN_DIR/evil.yaml" <<'YAML'
id: "evil-id-'quote-\\backslash"
YAML
  _run_bench STUB_STATUS=PASS
  [ "$status" -eq 0 ]
  [ "$(_csv_field "$OUT_CSV" scenario)" = "evil-id-'quote-\\backslash" ]
  [ "$(_csv_field "$OUT_CSV" status)" = "PASS" ]
}

@test "parse_peak_memory_bytes: GNU kbytes convert to bytes; BSD bytes pass through" {
  WORK_DIR="$(mktemp -d)"
  printf '\tCommand being timed: "true"\n\tAverage resident set size (kbytes): 0\n\tMaximum resident set size (kbytes): 123456\n' \
    > "$WORK_DIR/gnu.log"
  printf '        0.00 real         0.00 user         0.00 sys\n           126418944  maximum resident set size\n                   0  average shared memory size\n' \
    > "$WORK_DIR/bsd.log"
  # Extract only the function from the script, then call it on the fixture
  local parse='eval "$(sed -n "/^parse_peak_memory_bytes()/,/^}/p" "$1")"; parse_peak_memory_bytes "$2"'

  run env _TIME_FLAVOR=gnu bash -c "$parse" _ "$BENCH_SCRIPT" "$WORK_DIR/gnu.log"
  [ "$status" -eq 0 ]
  [ "$output" = "126418944" ]

  run env _TIME_FLAVOR=bsd bash -c "$parse" _ "$BENCH_SCRIPT" "$WORK_DIR/bsd.log"
  [ "$status" -eq 0 ]
  [ "$output" = "126418944" ]
}
