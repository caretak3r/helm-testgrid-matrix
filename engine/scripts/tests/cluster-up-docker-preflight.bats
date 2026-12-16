#!/usr/bin/env bats
# cluster-up-docker-preflight.bats — Docker daemon preflight in cluster-up.sh (fy2.13)
#
# All tools are stubs on a fake PATH dir; nothing real is started.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPT_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  BASH_CMD="$(command -v bash)"
  [ -x /opt/homebrew/bin/bash ] && BASH_CMD=/opt/homebrew/bin/bash

  FAKE_BIN_DIR="$(mktemp -d "${BATS_TMPDIR:-/tmp}/docker-preflight-XXXXX")"
  export FAKE_BIN_DIR
  export CLUSTER_NAME=helm-testgrid-matrix-bats-preflight
  unset KIND_EXPERIMENTAL_PROVIDER CTS_CNI K8S_VERSION KIND_CONFIG
  ERR_LINE="ERROR: Docker is not running. Start Docker, then run the command again."
}

teardown() {
  rm -rf "$FAKE_BIN_DIR"
}

# stub NAME EXIT_CODE — fake tool that logs its argv to $FAKE_BIN_DIR/NAME.log
stub() {
  printf '#!/bin/sh\necho "$*" >> "%s/%s.log"\nexit %s\n' \
    "$FAKE_BIN_DIR" "$1" "$2" > "$FAKE_BIN_DIR/$1"
  chmod +x "$FAKE_BIN_DIR/$1"
}

run_up() {
  run env "PATH=$FAKE_BIN_DIR:$PATH" "$@" "$BASH_CMD" "$SCRIPT_DIR/cluster-up.sh"
}

@test "kind: Docker down -> one-line error, no kind call, no JSON dump" {
  stub docker 1; stub kind 0; stub kubectl 0
  run_up PROVIDER=kind
  [ "$status" -eq 1 ]
  [[ "$output" == *"$ERR_LINE"* ]]
  [[ "$output" != *"Command Output"* ]]
  [ ! -s "$FAKE_BIN_DIR/kind.log" ]
}

@test "kind: Docker up -> preflight passes and kind creates the cluster" {
  stub docker 0; stub kind 0; stub kubectl 0
  run_up PROVIDER=kind
  [[ "$output" != *"Docker is not running"* ]]
  [ "$(grep -c 'create cluster' "$FAKE_BIN_DIR/kind.log")" -ge 1 ]
}

@test "kind with KIND_EXPERIMENTAL_PROVIDER=podman: Docker preflight is skipped" {
  stub docker 1; stub kind 0; stub kubectl 0
  run_up PROVIDER=kind KIND_EXPERIMENTAL_PROVIDER=podman
  [[ "$output" != *"Docker is not running"* ]]
  [ "$(grep -c 'create cluster' "$FAKE_BIN_DIR/kind.log")" -ge 1 ]
}

@test "k3d: Docker down -> one-line error, no k3d call" {
  stub docker 1; stub k3d 0; stub kubectl 0
  run_up PROVIDER=k3d
  [ "$status" -eq 1 ]
  [[ "$output" == *"$ERR_LINE"* ]]
  [ ! -s "$FAKE_BIN_DIR/k3d.log" ]
}

@test "gke: cloud provider never checks Docker" {
  stub docker 1; stub kubectl 0
  run_up PROVIDER=gke
  [[ "$output" != *"Docker is not running"* ]]
}

@test "--help with Docker down still exits 0 without a Docker error" {
  stub docker 1
  run env "PATH=$FAKE_BIN_DIR:$PATH" "$BASH_CMD" "$SCRIPT_DIR/cluster-up.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" != *"Docker is not running"* ]]
}

# PATH = stub dir + symlinks to only the system tools cluster-up.sh needs, so
# no real docker CLI is visible whatever the host has installed.
no_docker_path() {
  local tool dir bin_dir="$FAKE_BIN_DIR/system-tools"
  mkdir -p "$bin_dir"
  for tool in dirname grep tr sleep jq; do
    # search PATH for the executable file: `command -v` can name a builtin
    while IFS= read -r dir; do
      if [ -f "$dir/$tool" ] && [ -x "$dir/$tool" ]; then
        ln -sf "$dir/$tool" "$bin_dir/$tool"
        break
      fi
    done < <(printf '%s\n' "$PATH" | tr ':' '\n')
  done
  printf '%s' "$FAKE_BIN_DIR:$bin_dir"
}

@test "kind: docker CLI absent -> no Docker error, kind is called" {
  stub kind 0; stub kubectl 0
  local p; p="$(no_docker_path)"
  [ -z "$(PATH="$p" command -v docker || true)" ]
  run env "PATH=$p" PROVIDER=kind "$BASH_CMD" "$SCRIPT_DIR/cluster-up.sh"
  [[ "$output" != *"Docker is not running"* ]]
  [ "$(grep -c 'create cluster' "$FAKE_BIN_DIR/kind.log")" -ge 1 ]
}

@test "k3d: docker CLI absent -> no Docker error, k3d is called" {
  stub k3d 0; stub kubectl 0
  local p; p="$(no_docker_path)"
  [ -z "$(PATH="$p" command -v docker || true)" ]
  run env "PATH=$p" PROVIDER=k3d "$BASH_CMD" "$SCRIPT_DIR/cluster-up.sh"
  [[ "$output" != *"Docker is not running"* ]]
  [ "$(grep -c 'cluster create' "$FAKE_BIN_DIR/k3d.log")" -ge 1 ]
}
