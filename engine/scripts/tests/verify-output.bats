#!/usr/bin/env bats
# verify-output.bats — the prerequisite result line of verify.sh is a
# sentence that names what was found, not a list of =1/=yes flags.

setup() {
  SCRIPTS_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
  export KUBECONFIG="${BATS_TEST_TMPDIR}/kubeconfig"
  STUBS="${BATS_TEST_TMPDIR}/stubs"
  mkdir -p "$STUBS"
}

# stub_tools <name>...: put do-nothing executables on a private PATH.
stub_tools() {
  local t
  for t in "$@"; do
    printf '#!/bin/sh\nexit 0\n' > "$STUBS/$t"
    chmod +x "$STUBS/$t"
  done
}

run_verify() {
  # CONSUMER_PROJECT_DIR points nowhere, so the assert linter is skipped.
  PATH="$STUBS:/usr/bin:/bin" CONSUMER_PROJECT_DIR=/nonexistent \
    run "$BASH" "$SCRIPTS_DIR/verify.sh"
}

@test "verify.sh names only the cluster providers that are present" {
  stub_tools kind kubectl helm yq jq docker
  run_verify
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: all required tools are installed (kubectl, helm, yq, jq). Cluster providers found: kind."* ]]
  [[ "$output" != *"k3d"* ]]
  [[ "$output" != *"=1"* ]]
  [[ "$output" != *"=yes"* ]]
}

@test "verify.sh lists both cluster providers when both are present" {
  stub_tools kind k3d kubectl helm yq jq docker
  run_verify
  [ "$status" -eq 0 ]
  [[ "$output" == *"Cluster providers found: kind, k3d."* ]]
}

@test "verify.sh with VERIFY_TOOLS_ONLY=1 checks tools and lints no project" {
  stub_tools kind kubectl helm yq jq docker
  PATH="$STUBS:/usr/bin:/bin" VERIFY_TOOLS_ONLY=1 CONSUMER_PROJECT_DIR="$BATS_TEST_TMPDIR" \
    run "$BASH" "$SCRIPTS_DIR/verify.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: all required tools are installed"* ]]
  [[ "$output" != *"Linting consumer asserts"* ]]
}

@test "verify.sh with VERIFY_TOOLS_ONLY=1 still exits 1 when a tool is missing" {
  stub_tools kind kubectl helm jq docker
  # PATH is only the stub dir (plus dirname), so a yq in /usr/bin cannot hide the gap.
  ln -s "$(command -v dirname)" "$STUBS/dirname"
  PATH="$STUBS" VERIFY_TOOLS_ONLY=1 run "$BASH" "$SCRIPTS_DIR/verify.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISSING: yq"* ]]
}

@test "verify.sh with VERIFY_TOOLS_ONLY=0 still runs the full check" {
  stub_tools kind kubectl helm yq jq docker
  PATH="$STUBS:/usr/bin:/bin" VERIFY_TOOLS_ONLY=0 CONSUMER_PROJECT_DIR=/nonexistent \
    run "$BASH" "$SCRIPTS_DIR/verify.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: all required tools are installed"* ]]
  [[ "$output" == *"Linting consumer asserts"* ]]
}
