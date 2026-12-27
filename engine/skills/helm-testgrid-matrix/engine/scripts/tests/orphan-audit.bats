#!/usr/bin/env bats
# orphan-audit.bats — audit, --fix and re-audit branches of orphan-audit.sh
# (bead chart-test-swarm-5g0)
#
# Stub design: PATH holds only $BIN. kind, minikube and docker are shell stubs
# that keep their cluster names in files under $STATE (one name per line) and
# append each call to $LOG. A delete or rm removes the name from its file, so
# the --fix re-audit sees the new state. jq, grep, cat and mv are linked in
# because the script and the stubs call them; bash is linked in because the
# re-audit does `exec "$0"` and the script starts with `#!/usr/bin/env bash`.
# No real kind, minikube or docker, no network.

setup() {
  bats_require_minimum_version 1.5.0
  command -v jq >/dev/null || skip "jq required"
  SCRIPT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  BASH_CMD="$(command -v bash)"
  [ -x /opt/homebrew/bin/bash ] && BASH_CMD=/opt/homebrew/bin/bash

  BIN="$BATS_TEST_TMPDIR/bin"
  STATE="$BATS_TEST_TMPDIR/state"
  LOG="$BATS_TEST_TMPDIR/calls"
  mkdir -p "$BIN" "$STATE"
  : > "$LOG"
  for t in kind minikube docker network network-plain; do : > "$STATE/$t"; done
  export LOG STATE
  unset FAIL_DEL

  for t in jq grep cat mv; do ln -s "$(command -v "$t")" "$BIN/$t"; done
  ln -s "$BASH_CMD" "$BIN/bash"

  stub kind <<'EOF'
echo "kind $*" >> "$LOG"
case "$*" in
  "get clusters") cat "$STATE/kind" ;;
  "delete cluster --name "*)
    [ -z "$FAIL_DEL" ] || exit 1
    grep -vx -- "$4" "$STATE/kind" > "$STATE/kind.new"
    mv "$STATE/kind.new" "$STATE/kind" ;;
esac
exit 0
EOF
  stub minikube <<'EOF'
echo "minikube $*" >> "$LOG"
case "$*" in
  "profile list -o json") jq -Rn '{valid: [inputs | {Name: .}]}' < "$STATE/minikube" ;;
  "delete -p "*)
    grep -vx -- "$3" "$STATE/minikube" > "$STATE/minikube.new"
    mv "$STATE/minikube.new" "$STATE/minikube" ;;
esac
exit 0
EOF
  stub docker <<'EOF'
echo "docker $*" >> "$LOG"
case "$*" in
  "ps -a --format "*) cat "$STATE/docker" ;;
  "rm -f "*)
    grep -vx -- "$3" "$STATE/docker" > "$STATE/docker.new"
    mv "$STATE/docker.new" "$STATE/docker" ;;
  "network ls --filter label=helm-testgrid-matrix.owner "*) cat "$STATE/network" ;;
  "network ls "*) cat "$STATE/network" "$STATE/network-plain" ;;
  "network rm "*)
    [ -z "$FAIL_DEL" ] || exit 1
    grep -vx -- "$3" "$STATE/network" > "$STATE/network.new"
    mv "$STATE/network.new" "$STATE/network" ;;
esac
exit 0
EOF
}

# stub NAME: the body comes from stdin.
stub() {
  { echo '#!/bin/sh'; cat; } > "$BIN/$1"
  chmod +x "$BIN/$1"
}

# seed kind|minikube|docker NAME...: replace the cluster list of one tool.
seed() {
  local f="$1"; shift
  printf '%s\n' "$@" > "$STATE/$f"
}

audit() {
  run env "PATH=$BIN" "$BASH_CMD" -c 'ulimit -t 20; exec "$@"' _ "$BASH_CMD" "$SCRIPT_DIR/orphan-audit.sh" "$@"
}

seed_orphans() {
  seed kind helm-testgrid-matrix-k other-k
  seed minikube chart-test-swarm-m helm-testgrid-matrix-m
  seed docker helm-testgrid-matrix-d unrelated
  seed network helm-testgrid-matrix-n chart-test-swarm-n other-net
  seed network-plain helm-testgrid-matrix-plain
}

@test "orphan-audit: clean state passes and deletes nothing" {
  audit
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: zero helm-testgrid-matrix-* kind clusters"* ]]
  [[ "$output" == *"OK: zero helm-testgrid-matrix-* minikube profiles"* ]]
  [[ "$output" == *"OK: zero helm-testgrid-matrix-* docker containers"* ]]
  [[ "$output" == *"OK: zero helm-testgrid-matrix-* owned docker networks"* ]]
  [[ "$output" == *"Orphan audit PASSED"* ]]
  ! grep -qE ' (delete|rm) ' "$LOG"
}

@test "orphan-audit: report-only run lists all three kinds and deletes nothing" {
  seed_orphans
  audit
  [ "$status" -eq 1 ]
  [[ "$output" == *"1 helm-testgrid-matrix-* kind cluster(s)"* ]]
  [[ "$output" == *"2 helm-testgrid-matrix-* minikube profile(s)"* ]]
  [[ "$output" == *"1 helm-testgrid-matrix-* docker container(s)"* ]]
  [[ "$output" == *"- helm-testgrid-matrix-k"* ]]
  [[ "$output" == *"- chart-test-swarm-m (legacy chart-test-swarm prefix"* ]]
  [[ "$output" == *"- helm-testgrid-matrix-m"* ]]
  [[ "$output" == *"- helm-testgrid-matrix-d"* ]]
  [[ "$output" == *"2 helm-testgrid-matrix-* docker network(s)"* ]]
  [[ "$output" == *"- helm-testgrid-matrix-n"* ]]
  [[ "$output" == *"- chart-test-swarm-n (legacy chart-test-swarm prefix"* ]]
  [[ "$output" != *"other-net"* ]]
  [[ "$output" != *"helm-testgrid-matrix-plain"* ]]
  [[ "$output" != *"other-k"* ]]
  [[ "$output" != *"unrelated"* ]]
  [[ "$output" == *"use --fix"* ]]
  ! grep -qE ' (delete|rm) ' "$LOG"
}

@test "orphan-audit: --fix deletes each orphan then the re-audit passes" {
  seed_orphans
  audit --fix
  [ "$status" -eq 0 ]
  [[ "$output" == *"Orphan audit PASSED"* ]]
  [ "$(grep -cx 'kind delete cluster --name helm-testgrid-matrix-k' "$LOG")" -eq 1 ]
  [ "$(grep -cx 'minikube delete -p chart-test-swarm-m' "$LOG")" -eq 1 ]
  [ "$(grep -cx 'minikube delete -p helm-testgrid-matrix-m' "$LOG")" -eq 1 ]
  [ "$(grep -cx 'docker rm -f helm-testgrid-matrix-d' "$LOG")" -eq 1 ]
  [ "$(grep -cx 'docker network rm helm-testgrid-matrix-n' "$LOG")" -eq 1 ]
  [ "$(grep -cx 'docker network rm chart-test-swarm-n' "$LOG")" -eq 1 ]
  [ "$(grep -c '^docker network rm ' "$LOG")" -eq 2 ]
  # Once for the audit, once for the exec "$0" re-audit.
  [ "$(grep -cx 'kind get clusters' "$LOG")" -eq 2 ]
}

@test "orphan-audit: --fix that cannot delete reports it and fails the re-audit" {
  seed kind helm-testgrid-matrix-k
  export FAIL_DEL=1
  audit --fix
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED to delete: helm-testgrid-matrix-k"* ]]
  [[ "$output" == *"Orphan audit FAILED"* ]]
}

@test "orphan-audit: unknown option exits 1 before any tool call" {
  audit --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"unknown option: --bogus"* ]]
  [ ! -s "$LOG" ]
}
