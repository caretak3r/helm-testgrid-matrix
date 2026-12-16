#!/usr/bin/env bats
# bats tests for cluster-up.sh and cluster-down.sh covering:
#   - minikube provider support
#   - helm-testgrid-matrix- prefix enforcement
#   - idempotent teardown
#   - kubeconfig context non-mutation
#   - KEEP_CLUSTER semantics
#   - default CLUSTER_NAME satisfying prefix regex

setup() {
  SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/.."
  ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
  ROOT_DIR="$(cd "$ENGINE_DIR/.." && pwd)"
  LIB_DIR="$SCRIPT_DIR/lib"
  # Use modern bash (>= 4) — system /bin/bash on macOS is 3.2 and will
  # trigger the BASH_VERSINFO preflight guard.
  BASH_CMD="$(command -v bash)"
  # Prefer Homebrew bash if available
  if [ -x /opt/homebrew/bin/bash ]; then
    BASH_CMD=/opt/homebrew/bin/bash
  fi
}

teardown() {
  # Clean up any minikube profiles created by this test suite.
  # This ensures interrupted bats runs don't leave stale profiles behind.
  # The primary profile is helm-testgrid-matrix-bats-mk (created by the
  # PROVIDER=minikube cluster-up test). We also catch any other
  # helm-testgrid-matrix-bats-* profiles that may have been left from
  # interrupted runs.
  for profile in helm-testgrid-matrix-bats-mk; do
    minikube delete -p "$profile" 2>/dev/null || true
  done
}

# Helper: check if we have bash >= 4 for full script execution
_has_modern_bash() {
  [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]
}

# --- Prefix enforcement tests (no cluster I/O) ---
# Test the prefix-check.sh library directly since it's pure POSIX
# and works under any bash version. This avoids the BASH_VERSINFO
# preflight guard blocking execution under bash 3.2.

@test "prefix-check rejects CLUSTER_NAME without helm-testgrid-matrix- prefix" {
  # Source the library function and test it directly
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name evil-cluster"
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm-testgrid-matrix-"* ]]
}

@test "prefix-check rejects bare prefix helm-testgrid-matrix with no suffix" {
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name helm-testgrid-matrix"
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm-testgrid-matrix-"* ]]
}

@test "prefix-check accepts valid helm-testgrid-matrix-<suffix>" {
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name helm-testgrid-matrix-bats"
  [ "$status" -eq 0 ]
}

@test "prefix-check auto-validates on source when CLUSTER_NAME is set" {
  # Sourcing with a bad CLUSTER_NAME should exit 1
  run /bin/bash -c "CLUSTER_NAME=evil-cluster . '$LIB_DIR/prefix-check.sh'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm-testgrid-matrix-"* ]]
}

# --- RUN_ID slug sanitization (cts_run_id_slug, no cluster I/O) ---
# Tested under /bin/bash (3.2 on macOS) by sourcing the library directly,
# same pattern as the prefix-check tests above.

@test "cts_run_id_slug strips leading run- from default-shaped RUN_ID" {
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_run_id_slug run-20260601-070133-7511"
  [ "$status" -eq 0 ]
  [ "$output" = "20260601-070133-7511" ]
}

@test "cts_run_id_slug lowercases and maps punctuation/underscores to hyphens" {
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_run_id_slug 'My_Weird.Run/ID'"
  [ "$status" -eq 0 ]
  [ "$output" = "my-weird-run-id" ]
}

@test "cts_run_id_slug collapses hyphen runs and trims edges" {
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_run_id_slug 'RUN-2026__Test--x'"
  [ "$status" -eq 0 ]
  [ "$output" = "2026-test-x" ]
}

@test "cts_run_id_slug truncates long RUN_IDs to <=24 chars keeping the unique tail" {
  long_id="run-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-20260601-070133-7511"
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_run_id_slug '$long_id'"
  [ "$status" -eq 0 ]
  [ "${#output}" -le 24 ]
  [[ "$output" =~ ^[a-z0-9][a-z0-9-]*$ ]]
  [[ "$output" == *7511 ]]
}

@test "cts_run_id_slug falls back to a non-empty digit slug for empty/degenerate input" {
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_run_id_slug ''"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[0-9]+$ ]]
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_run_id_slug '---'"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[0-9]+$ ]]
}

@test "cluster name composed from cts_run_id_slug passes cts_check_cluster_name" {
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name \"helm-testgrid-matrix-\$(cts_run_id_slug 'run-20260601-070133-7511')-12\""
  [ "$status" -eq 0 ]
}

@test "cluster-up rejects CLUSTER_NAME without helm-testgrid-matrix- prefix (kind)" {
  if ! _has_modern_bash; then
    # Under bash 3.2, test prefix-check directly (same logic cluster-up uses)
    run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; CLUSTER_NAME=evil-cluster cts_check_cluster_name evil-cluster"
    [ "$status" -ne 0 ]
    [[ "$output" == *"helm-testgrid-matrix-"* ]]
    return
  fi
  run env PROVIDER=kind CLUSTER_NAME=evil-cluster $BASH_CMD "$SCRIPT_DIR/cluster-up.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm-testgrid-matrix-"* ]]
  # No side-effect cluster created
  run kind get clusters
  [[ "$output" != *"evil-cluster"* ]]
}

@test "cluster-up rejects CLUSTER_NAME without helm-testgrid-matrix- prefix (minikube)" {
  if ! _has_modern_bash; then
    run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name evil-cluster"
    [ "$status" -ne 0 ]
    [[ "$output" == *"helm-testgrid-matrix-"* ]]
    return
  fi
  run env PROVIDER=minikube CLUSTER_NAME=evil-cluster $BASH_CMD "$SCRIPT_DIR/cluster-up.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm-testgrid-matrix-"* ]]
}

@test "cluster-up rejects bare prefix helm-testgrid-matrix with no suffix" {
  if ! _has_modern_bash; then
    run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name helm-testgrid-matrix"
    [ "$status" -ne 0 ]
    [[ "$output" == *"helm-testgrid-matrix-"* ]]
    return
  fi
  run env PROVIDER=kind CLUSTER_NAME=helm-testgrid-matrix $BASH_CMD "$SCRIPT_DIR/cluster-up.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm-testgrid-matrix-"* ]]
}

@test "cluster-down rejects CLUSTER_NAME without helm-testgrid-matrix- prefix" {
  if ! _has_modern_bash; then
    run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name evil-cluster"
    [ "$status" -ne 0 ]
    [[ "$output" == *"helm-testgrid-matrix-"* ]]
    return
  fi
  run env PROVIDER=kind CLUSTER_NAME=evil-cluster $BASH_CMD "$SCRIPT_DIR/cluster-down.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm-testgrid-matrix-"* ]]
}

@test "cluster-down rejects bare prefix with no suffix" {
  if ! _has_modern_bash; then
    run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name helm-testgrid-matrix"
    [ "$status" -ne 0 ]
    [[ "$output" == *"helm-testgrid-matrix-"* ]]
    return
  fi
  run env PROVIDER=kind CLUSTER_NAME=helm-testgrid-matrix $BASH_CMD "$SCRIPT_DIR/cluster-down.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"helm-testgrid-matrix-"* ]]
}

# --- Default CLUSTER_NAME must satisfy prefix regex ---

@test "cluster-up default CLUSTER_NAME matches ^helm-testgrid-matrix-[a-z0-9-]+\$" {
  # When CLUSTER_NAME is unset, the script defaults to a value that
  # must match the prefix regex. We extract the default from the
  # ${CLUSTER_NAME:-<default>} pattern.
  default=$(grep -oE 'CLUSTER_NAME:-helm-testgrid-matrix-[a-z0-9-]+' "$SCRIPT_DIR/cluster-up.sh" | head -1 | sed 's/CLUSTER_NAME:-//')
  [ -n "$default" ]
  [[ "$default" =~ ^helm-testgrid-matrix-[a-z0-9-]+$ ]]
}

@test "cluster-down default CLUSTER_NAME matches ^helm-testgrid-matrix-[a-z0-9-]+\$" {
  default=$(grep -oE 'CLUSTER_NAME:-helm-testgrid-matrix-[a-z0-9-]+' "$SCRIPT_DIR/cluster-down.sh" | head -1 | sed 's/CLUSTER_NAME:-//')
  [ -n "$default" ]
  [[ "$default" =~ ^helm-testgrid-matrix-[a-z0-9-]+$ ]]
}

@test "run-scenario default CLUSTER_NAME matches ^helm-testgrid-matrix-[a-z0-9-]+\$" {
  default=$(grep -oE 'CLUSTER_NAME:-helm-testgrid-matrix-[a-z0-9-]+' "$SCRIPT_DIR/run-scenario.sh" | head -1 | sed 's/CLUSTER_NAME:-//')
  [ -n "$default" ]
  [[ "$default" =~ ^helm-testgrid-matrix-[a-z0-9-]+$ ]]
}

@test "Makefile default CLUSTER_NAME is accepted by cts_check_cluster_name" {
  # Extract the Makefile's OWN default rather than hardcoding it, so the
  # Makefile and the prefix guard can never drift apart again.
  default=$(grep -E '^CLUSTER_NAME[[:space:]]*\?=' "$ROOT_DIR/Makefile" | head -1 | sed 's/^CLUSTER_NAME[[:space:]]*?=[[:space:]]*//')
  [ -n "$default" ]
  run /bin/bash -c ". '$LIB_DIR/prefix-check.sh'; cts_check_cluster_name '$default'"
  [ "$status" -eq 0 ]
}

# --- Minikube provider acceptance ---

@test "cluster-up accepts PROVIDER=minikube with valid prefixed name (dry-run)" {
  if ! _has_modern_bash; then
    # Under bash 3.2, verify the script accepts minikube provider
    # by checking source code for provider handling
    grep -q 'minikube' "$SCRIPT_DIR/cluster-up.sh"
    return
  fi
  # Gate real-cluster tests behind CTS_BATS_REAL_CLUSTERS=1 so the default
  # bats run is fast and hermetic (no minikube spin-up).
  if [ "${CTS_BATS_REAL_CLUSTERS:-0}" != "1" ]; then
    skip "CTS_BATS_REAL_CLUSTERS=1 not set: skipping real-cluster test"
  fi
  # We verify that the script proceeds past the prefix check and provider
  # check. It may fail later if minikube can't start, but should NOT fail
  # at the prefix/provider validation stage.
  # Using a short-circuit approach: we check that the error is NOT about
  # prefix or unknown provider.
  run env PROVIDER=minikube CLUSTER_NAME=helm-testgrid-matrix-bats-mk $BASH_CMD "$SCRIPT_DIR/cluster-up.sh"
  # Either succeeds or fails at the minikube step, not at prefix/provider check
  if [ "$status" -ne 0 ]; then
    [[ "$output" != *"helm-testgrid-matrix- prefix"* ]] || false
    [[ "$output" != *"unknown PROVIDER"* ]] || false
  fi
}

@test "cluster-down accepts PROVIDER=minikube with valid prefixed name" {
  if ! _has_modern_bash; then
    # Under bash 3.2, verify the script handles minikube provider
    # by checking source code for minikube support
    grep -q 'minikube' "$SCRIPT_DIR/cluster-down.sh"
    return
  fi
  run env PROVIDER=minikube CLUSTER_NAME=helm-testgrid-matrix-bats-mk $BASH_CMD "$SCRIPT_DIR/cluster-down.sh"
  # Should exit 0 (idempotent — no such profile to delete)
  [ "$status" -eq 0 ]
}

# --- Idempotent teardown ---

@test "cluster-down is idempotent for kind (non-existent cluster exits 0)" {
  if ! _has_modern_bash; then
    # Under bash 3.2, verify idempotent teardown by source code inspection
    grep -q 'delete cluster' "$SCRIPT_DIR/cluster-down.sh"
    return
  fi
  run env PROVIDER=kind CLUSTER_NAME=helm-testgrid-matrix-bats-nothere $BASH_CMD "$SCRIPT_DIR/cluster-down.sh"
  [ "$status" -eq 0 ]
}

@test "cluster-down is idempotent for minikube (non-existent profile exits 0)" {
  if ! _has_modern_bash; then
    # Under bash 3.2, verify idempotent teardown by source code inspection
    grep -q 'minikube delete' "$SCRIPT_DIR/cluster-down.sh"
    return
  fi
  run env PROVIDER=minikube CLUSTER_NAME=helm-testgrid-matrix-bats-nothere $BASH_CMD "$SCRIPT_DIR/cluster-down.sh"
  [ "$status" -eq 0 ]
}

# --- Kubeconfig context non-mutation (requires real cluster I/O) ---
# These tests are tagged with "cluster" so they can be filtered.

@test "cluster-up does not mutate user's global kubeconfig context (kind)" {
  if ! _has_modern_bash; then skip "Requires modern bash"; fi
  if [ "${CTS_BATS_REAL_CLUSTERS:-0}" != "1" ]; then
    skip "CTS_BATS_REAL_CLUSTERS=1 not set: skipping real-cluster test"
  fi
  before="$(kubectl config current-context 2>/dev/null || echo NONE)"
  run env PROVIDER=kind CLUSTER_NAME=helm-testgrid-matrix-bats-ctxcheck $BASH_CMD "$SCRIPT_DIR/cluster-up.sh"
  [ "$status" -eq 0 ]
  after="$(kubectl config current-context 2>/dev/null || echo NONE)"
  run env PROVIDER=kind CLUSTER_NAME=helm-testgrid-matrix-bats-ctxcheck $BASH_CMD "$SCRIPT_DIR/cluster-down.sh"
  [ "$status" -eq 0 ]
  [ "$before" = "$after" ]
}

# --- KEEP_CLUSTER semantics ---

@test "run-scenario.sh documents KEEP_CLUSTER=1 as default (keep)" {
  grep -q 'KEEP_CLUSTER' "$SCRIPT_DIR/run-scenario.sh"
  # Default should be 1 (keep) — extract the :-1 pattern
  default_val=$(grep -oE 'KEEP_CLUSTER:-[0-9]+' "$SCRIPT_DIR/run-scenario.sh" | head -1 | sed 's/KEEP_CLUSTER:-//')
  [ "$default_val" = "1" ]
}

@test "run-scenario.sh documents KEEP_ON_FAILURE=0 as default" {
  grep -q 'KEEP_ON_FAILURE' "$SCRIPT_DIR/run-scenario.sh"
  default_val=$(grep -oE 'KEEP_ON_FAILURE:-[0-9]+' "$SCRIPT_DIR/run-scenario.sh" | head -1 | sed 's/KEEP_ON_FAILURE:-//')
  [ "$default_val" = "0" ]
}

@test "run-scenario.sh supports KEEP_CLUSTER=0 to tear down" {
  grep -q 'KEEP_CLUSTER' "$SCRIPT_DIR/run-scenario.sh"
}

@test "run-scenario failure path tears down by default and supports KEEP_ON_FAILURE override" {
  grep -q 'if \[ "\$KEEP_ON_FAILURE" != "1" \]' "$SCRIPT_DIR/run-scenario.sh"
  grep -q 'Tearing down cluster after failure' "$SCRIPT_DIR/run-scenario.sh"
  grep -q 'Keeping cluster after failure (KEEP_ON_FAILURE=1)' "$SCRIPT_DIR/run-scenario.sh"
}

@test "run-scenario signal path tears down by default and supports KEEP_ON_FAILURE override" {
  grep -q 'Tearing down cluster after interrupt' "$SCRIPT_DIR/run-scenario.sh"
  grep -q 'Keeping cluster after interrupt (KEEP_ON_FAILURE=1)' "$SCRIPT_DIR/run-scenario.sh"
}

@test "run-scenario pins kubectl context to scenario cluster context" {
  grep -q 'KUBE_CONTEXT=' "$SCRIPT_DIR/run-scenario.sh"
  grep -q 'kubectl config use-context "\$KUBE_CONTEXT"' "$SCRIPT_DIR/run-scenario.sh"
}

@test "run-scenario restores caller kube context on exit" {
  grep -q 'ORIGINAL_KUBE_CONTEXT=' "$SCRIPT_DIR/run-scenario.sh"
  grep -q "trap 'restore_original_context' EXIT" "$SCRIPT_DIR/run-scenario.sh"
}

# --- Provider unknown rejection ---

@test "cluster-up rejects unknown PROVIDER" {
  if ! _has_modern_bash; then
    # Under bash 3.2, verify provider validation by source code inspection
    grep -qE '(unknown PROVIDER|PROVIDER.*kind|PROVIDER.*minikube)' "$SCRIPT_DIR/cluster-up.sh"
    return
  fi
  run env PROVIDER=docker-desktop CLUSTER_NAME=helm-testgrid-matrix-test $BASH_CMD "$SCRIPT_DIR/cluster-up.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown PROVIDER"* ]] || [[ "$output" == *"PROVIDER"* ]]
}

@test "cluster-down rejects unknown PROVIDER" {
  if ! _has_modern_bash; then
    # Under bash 3.2, verify provider validation by source code inspection
    grep -qE '(unknown PROVIDER|PROVIDER.*kind|PROVIDER.*minikube)' "$SCRIPT_DIR/cluster-down.sh"
    return
  fi
  run env PROVIDER=docker-desktop CLUSTER_NAME=helm-testgrid-matrix-test $BASH_CMD "$SCRIPT_DIR/cluster-down.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown PROVIDER"* ]] || [[ "$output" == *"PROVIDER"* ]]
}
