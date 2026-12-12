#!/usr/bin/env bats
# test_orphan_invariant.bats — VAL-ENGINE-023, VAL-ENGINE-024, VAL-CROSS-016,
# VAL-CROSS-017: post-run, no helm-testgrid-matrix-* clusters or containers remain.

SCRIPTS_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../scripts"

# Use modern bash (>= 4) — system /bin/bash on macOS is 3.2 and will
# trigger the BASH_VERSINFO preflight guard.
BASH_CMD="$(command -v bash)"
if [ -x /opt/homebrew/bin/bash ]; then
  BASH_CMD=/opt/homebrew/bin/bash
fi

@test "orphan-audit.sh exits 0 when no orphans exist" {
  # In a clean environment (no active runs), the audit should find nothing.
  run $BASH_CMD "$SCRIPTS_DIR/orphan-audit.sh"
  [ $status -eq 0 ]
  [[ "$output" == *"zero helm-testgrid-matrix-* kind clusters"* ]]
  [[ "$output" == *"zero helm-testgrid-matrix-* minikube profiles"* ]]
  [[ "$output" == *"zero helm-testgrid-matrix-* docker containers"* ]]
}

@test "orphan-audit.sh --help exits 0" {
  run $BASH_CMD "$SCRIPTS_DIR/orphan-audit.sh" --help
  [ $status -eq 0 ]
  [[ "$output" == *"Usage"* ]]
  [[ "$output" == *"orphan-audit.sh"* ]]
}

@test "orphan-audit reports legacy chart-test-swarm- prefix clusters" {
  # Hermetic: PATH stubs shadow the real kind/minikube/docker.
  FAKE_BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$FAKE_BIN"
  cat > "$FAKE_BIN/kind" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = get ] && printf 'chart-test-swarm-old-1\nsomeone-elses-cluster\n'
exit 0
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/minikube"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/docker"
  chmod +x "$FAKE_BIN/kind" "$FAKE_BIN/minikube" "$FAKE_BIN/docker"

  PATH="$FAKE_BIN:$PATH" run $BASH_CMD "$SCRIPTS_DIR/orphan-audit.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"chart-test-swarm-old-1"* ]]
  [[ "$output" == *"legacy chart-test-swarm prefix"* ]]
  [[ "$output" != *"someone-elses-cluster"* ]]
}
