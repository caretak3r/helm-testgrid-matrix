#!/usr/bin/env bats
# build-dashboard.bats — missing-uv path of build-dashboard.sh (bead chart-test-swarm-5g0)
#
# The script is best-effort: a host without uv gets a warning and exit 0, so
# `make dashboard` and aggregate.sh do not fail. PATH holds only $SHIM, so a
# real uv on the host is never found.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPT_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  BASH_CMD="$(command -v bash)"
  [ -x /opt/homebrew/bin/bash ] && BASH_CMD=/opt/homebrew/bin/bash

  SHIM="$(mktemp -d "${BATS_TMPDIR:-/tmp}/build-dashboard-XXXXX")"
  # The script calls dirname; everything else it needs is a bash builtin.
  ln -s "$(command -v dirname)" "$SHIM/dirname"
}

teardown() {
  rm -rf "$SHIM"
}

@test "missing uv: warns on stderr, exits 0, builds nothing" {
  run env "PATH=$SHIM" "REPORTS_DIR=$SHIM/reports" "DASHBOARD_OUT=$SHIM/out" \
    "$BASH_CMD" "$SCRIPT_DIR/build-dashboard.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN: uv missing"* ]]
  [ ! -e "$SHIM/out" ]
}

@test "uv on PATH: testgrid build gets reports, out and scenarios args" {
  printf '#!/bin/sh\necho "$*" >> "%s/uv.log"\nexit 0\n' "$SHIM" > "$SHIM/uv"
  chmod +x "$SHIM/uv"
  mkdir "$SHIM/scenarios"
  local head="run testgrid build --reports $SHIM/reports --out $SHIM/out"

  run env "PATH=$SHIM" "REPORTS_DIR=$SHIM/reports" "DASHBOARD_OUT=$SHIM/out" \
    "SCENARIOS_DIR=$SHIM/scenarios" "$BASH_CMD" "$SCRIPT_DIR/build-dashboard.sh"
  [ "$status" -eq 0 ]
  run env "PATH=$SHIM" "REPORTS_DIR=$SHIM/reports" "DASHBOARD_OUT=$SHIM/out" \
    "SCENARIOS_DIR=$SHIM/scenarios" "$BASH_CMD" "$SCRIPT_DIR/build-dashboard.sh" run-x
  [ "$status" -eq 0 ]

  [ "$(wc -l < "$SHIM/uv.log" | tr -d ' ')" -eq 2 ]
  [ "$(sed -n 1p "$SHIM/uv.log")" = "$head --scenarios $SHIM/scenarios" ]
  [ "$(sed -n 2p "$SHIM/uv.log")" = "$head --run run-x --scenarios $SHIM/scenarios" ]
}

@test "make dashboard passes the explicit scenarios dir of PROJECT" {
  command -v make >/dev/null 2>&1 || skip "make required"
  run make -n -C "$SCRIPT_DIR/../.." dashboard PROJECT=/proj
  [ "$status" -eq 0 ]
  [[ "$output" == *'SCENARIOS_DIR="/proj/chart-test/scenarios"'* ]]
  [[ "$output" == *"build-dashboard.sh"* ]]
}
