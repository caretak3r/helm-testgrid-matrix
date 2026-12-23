#!/usr/bin/env bats
# sweep-scenarios.bats — argument, tool-bootstrap and result branches of
# sweep-scenarios.sh (bead chart-test-swarm-5g0)
#
# Stub design: every tool the script calls is a shell stub under $BIN, and each
# call is appended to $LOG. Tests 1-5 run with PATH=$BIN (only dirname linked
# in), so a real check-jsonschema or uv on the host is never found. Tests 6-8
# put a check-jsonschema stub first on the real PATH; they need the real yq
# and jq that the script itself calls. No network, no kind, no docker.

setup() {
  bats_require_minimum_version 1.5.0
  SCRIPT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  BASH_CMD="$(command -v bash)"
  [ -x /opt/homebrew/bin/bash ] && BASH_CMD=/opt/homebrew/bin/bash

  BIN="$BATS_TEST_TMPDIR/bin"
  LOG="$BATS_TEST_TMPDIR/calls"
  ROOT="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$BIN"
  : > "$LOG"
  export LOG
}

# stub NAME: the body comes from stdin.
stub() {
  { echo '#!/bin/sh'; cat; } > "$BIN/$1"
  chmod +x "$BIN/$1"
}

# Tests 1-5: only dirname is on PATH.
run_bare() {
  ln -sf "$(command -v dirname)" "$BIN/dirname"
  run env "PATH=$BIN" "$BASH_CMD" -c 'ulimit -t 20; exec "$@"' _ "$BASH_CMD" "$SCRIPT_DIR/sweep-scenarios.sh" "$@"
}

# Tests 6-8: a check-jsonschema stub shadows any real one; uv is never called.
run_with_checker() {
  command -v yq >/dev/null && command -v jq >/dev/null || skip "yq and jq required"
  stub check-jsonschema <<'EOF'
echo "cj $*" >> "$LOG"
if [ -n "$CJ_FAIL" ]; then echo "schema boom" >&2; exit 1; fi
exit 0
EOF
  run env "PATH=$BIN:$PATH" "$BASH_CMD" -c 'ulimit -t 20; exec "$@"' _ "$BASH_CMD" "$SCRIPT_DIR/sweep-scenarios.sh" "$@"
}

make_scenario() {
  mkdir -p "$ROOT/scenarios"
  cat > "$ROOT/scenarios/t.yaml" <<'EOF'
id: t
cluster: {provider: kind}
product: {chart: chart/, release: t, namespace: t}
asserts: [{type: pods-ready, namespace: t}]
EOF
  echo '{}' > "$BATS_TEST_TMPDIR/schema.json"
}

@test "sweep: unknown option exits 1" {
  run_bare --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"unknown option: --bogus"* ]]
}

@test "sweep: missing search root exits 1" {
  run_bare --root "$BATS_TEST_TMPDIR/nope"
  [ "$status" -eq 1 ]
  [[ "$output" == *"search root not found"* ]]
}

@test "sweep: missing schema file exits 1" {
  run_bare --schema "$BATS_TEST_TMPDIR/no.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"schema not found"* ]]
}

@test "sweep: no check-jsonschema and no uv exits 1" {
  mkdir -p "$ROOT"
  echo '{}' > "$BATS_TEST_TMPDIR/schema.json"
  run_bare --root "$ROOT" --schema "$BATS_TEST_TMPDIR/schema.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"uv not available"* ]]
}

@test "sweep: both uv installs fail, the pip fallback still runs" {
  mkdir -p "$ROOT"
  echo '{}' > "$BATS_TEST_TMPDIR/schema.json"
  stub uv <<'EOF'
echo "uv $*" >> "$LOG"
exit 1
EOF
  run_bare --root "$ROOT" --schema "$BATS_TEST_TMPDIR/schema.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not install check-jsonschema"* ]]
  grep -qx 'uv tool install check-jsonschema' "$LOG"
  grep -qx 'uv pip install --system check-jsonschema' "$LOG"
}

@test "sweep: empty root warns and exits 0" {
  # Characterizes the documented exit "$FAIL": FAIL is 0 here, so no scenarios is not an error.
  mkdir -p "$ROOT"
  echo '{}' > "$BATS_TEST_TMPDIR/schema.json"
  run_with_checker --root "$ROOT" --schema "$BATS_TEST_TMPDIR/schema.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no scenario YAMLs found"* ]]
}

@test "sweep: valid scenario passes and the schema argument reaches the checker" {
  make_scenario
  run_with_checker --root "$ROOT" --schema "$BATS_TEST_TMPDIR/schema.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 passed, 0 failed"* ]]
  [[ "$output" == *"depth enforcement passed"* ]]
  grep -qF "cj --schemafile $BATS_TEST_TMPDIR/schema.json $ROOT/scenarios/t.yaml" "$LOG"
}

@test "sweep: checker failure is counted, listed and its error shown" {
  make_scenario
  export CJ_FAIL=1
  run_with_checker --root "$ROOT" --schema "$BATS_TEST_TMPDIR/schema.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"0 passed, 1 failed"* ]]
  [[ "$output" == *"FAIL: "*"scenarios/t.yaml"* ]]
  [[ "$output" == *"       schema boom"* ]]
  [[ "$output" == *"Failed scenarios/checks"*"    "*"scenarios/t.yaml"* ]]
}
