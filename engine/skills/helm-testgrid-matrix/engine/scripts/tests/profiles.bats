#!/usr/bin/env bats
# Validate the effective plan without a cluster, including when sourced by a runner.

setup() {
  VALIDATOR="$BATS_TEST_DIRNAME/../lib/profile-validate.sh"
  export PATH="$BATS_TEST_TMPDIR:$PATH"
  for tool in kind docker kubectl helm; do
    printf '%s\n' '#!/bin/sh' 'echo "$0" >> "$BATS_TEST_TMPDIR/calls"' 'exit 1' > "$BATS_TEST_TMPDIR/$tool"
    chmod +x "$BATS_TEST_TMPDIR/$tool"
  done
}

teardown() {
  [ ! -e "$BATS_TEST_TMPDIR/calls" ]
}

check_plan() {
  run bash "$VALIDATOR" "$1" "$2"
  [ "$status" -eq 0 ]
  jq -e --arg profile "$1" --arg cni "$3" --arg mode "$4" --arg addons "$5" '
    .cluster_profile == $profile and .cni == $cni and
    .istio_mode == (if $mode == "" then null else $mode end) and
    .enabled_addons == ($addons | split(","))
  ' <<< "$output"
}

reject_plan() {
  run bash "$VALIDATOR" "$1" "$2"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$3"* && "$output" == *"${4:-}"* ]]
}

@test "profiles: six presets resolve to concrete CNI, mesh mode and addons" {
  check_plan vanilla "" kindnet "" ""
  check_plan core "" kindnet "" cert-manager,ingress-nginx
  check_plan cni-cilium "" cilium "" cilium
  check_plan mesh-istio-sidecar "" kindnet sidecar istio
  check_plan mesh-istio-ambient "" kindnet ambient istio
  check_plan mesh-linkerd "" kindnet "" linkerd
}

@test "profiles: toggle addons in order and never install duplicates" {
  check_plan core '-ingress-nginx,+traefik,cert-manager,kong,contour,envoy-gateway,metallb,gatekeeper,kyverno' \
    kindnet "" cert-manager,traefik,kong,contour,envoy-gateway,metallb,gatekeeper,kyverno
  check_plan vanilla 'istio,cert-manager' kindnet sidecar istio,cert-manager
  check_plan vanilla 'istio,ambient' kindnet ambient istio
  check_plan vanilla 'istio,-ambient' kindnet sidecar istio
  check_plan mesh-istio-ambient '-ambient,-istio,istio' kindnet sidecar istio
  check_plan mesh-istio-ambient '-istio,+linkerd' kindnet "" linkerd
  check_plan mesh-istio-sidecar '-sidecar,ambient' kindnet ambient istio
  check_plan vanilla 'cilium,-kindnet' cilium "" cilium
}

@test "profiles: Cilium and kindnet conflict in either order and one CNI is required" {
  reject_plan vanilla cilium cilium kindnet
  reject_plan cni-cilium kindnet kindnet cilium
  reject_plan cni-cilium -cilium CNI
}

@test "profiles: reject competing meshes from presets or explicit toggles" {
  reject_plan mesh-istio-ambient linkerd istio linkerd
  reject_plan mesh-linkerd istio linkerd istio
  reject_plan vanilla linkerd,istio linkerd istio
}

@test "profiles: reject simultaneous Istio modes and orphaned modes" {
  reject_plan mesh-istio-sidecar ambient sidecar ambient
  reject_plan mesh-istio-ambient sidecar sidecar ambient
  reject_plan vanilla istio,ambient,sidecar sidecar ambient
  reject_plan vanilla ambient ambient istio
  reject_plan mesh-istio-sidecar -sidecar sidecar istio
  reject_plan mesh-istio-ambient -ambient ambient istio
  reject_plan vanilla istio,-sidecar sidecar istio
}

@test "profiles: a new matrix pair applies to presets and toggles without script changes" {
  local engine="$BATS_TEST_TMPDIR/engine"
  mkdir -p "$engine/scripts/lib" "$engine/profiles"
  cp -f "$VALIDATOR" "$engine/scripts/lib/"
  cp -f "$BATS_TEST_DIRNAME"/../../profiles/*.yaml "$engine/profiles/"
  yq -i '.conflicts += [["traefik", "ingress-nginx"]]' "$engine/profiles/addons.yaml"
  VALIDATOR="$engine/scripts/lib/profile-validate.sh"
  reject_plan core traefik traefik ingress-nginx
  reject_plan vanilla traefik,ingress-nginx traefik ingress-nginx
  check_plan core 'traefik,-ingress-nginx' kindnet "" cert-manager,traefik
}

@test "profiles: reject unknown profiles, unknown toggles and malformed lists" {
  reject_plan ../core "" 'unknown profile' '../core'
  reject_plan vanilla unknown 'unknown addon' unknown
  reject_plan core -typo 'unknown addon' typo
  reject_plan core 'kong,,kyverno' 'unknown addon'
  reject_plan vanilla '++kong' 'unknown addon'
}

@test "profiles: sourced validator returns failure without a partial plan or exiting its caller" {
  run bash -eu -c '
    source "$1"
    if cts_validate_profile vanilla cilium > "$2"; then exit 1; fi
    test ! -s "$2"
    cts_validate_profile vanilla
  ' _ "$VALIDATOR" "$BATS_TEST_TMPDIR/plan"
  [ "$status" -eq 0 ]
  [[ "$output" == *kindnet* && "$output" == *vanilla* ]]
}
