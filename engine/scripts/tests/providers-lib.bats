#!/usr/bin/env bats
# providers-lib.bats — lib/providers.sh reads the provider manifest correctly.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPT_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  . "$SCRIPT_DIR/lib/providers.sh"
}

@test "local providers report lifecycle local" {
  for p in kind minikube k3d; do
    [ "$(provider_lifecycle "$p")" = "local" ]
  done
}

@test "cloud providers report lifecycle authored-only" {
  for p in gke eks aks; do
    [ "$(provider_lifecycle "$p")" = "authored-only" ]
  done
}

@test "the manifest is read with no yq on PATH" {
  mkdir "$BATS_TEST_TMPDIR/bin"
  ln -s "$(command -v dirname)" "$BATS_TEST_TMPDIR/bin/dirname"
  run env PATH="$BATS_TEST_TMPDIR/bin" "$BASH" -c ". '$SCRIPT_DIR/lib/providers.sh'; provider_context k3d c1"
  [ "$output" = "k3d-c1" ]
}

@test "unsupported or empty providers report unknown" {
  [ "$(provider_lifecycle vcluster)" = "unknown" ]
  [ "$(provider_lifecycle "")" = "unknown" ]
}

@test "provider_is_cloud is true only for authored-only providers" {
  provider_is_cloud gke
  ! provider_is_cloud kind
  ! provider_is_cloud ""
  ! provider_is_cloud vcluster
}

@test "provider_context prefixes local providers and is empty for the rest" {
  [ "$(provider_context kind c1)" = "kind-c1" ]
  [ "$(provider_context minikube c1)" = "c1" ]
  [ "$(provider_context k3d c1)" = "k3d-c1" ]
  [ -z "$(provider_context gke c1)" ]
  [ -z "$(provider_context vcluster c1)" ]
}

@test "query metacharacters in a provider name are plain data" {
  run provider_lifecycle 'kind"] | .x'
  [ "$status" -eq 0 ]
  [ "$output" = "unknown" ]
}

@test "a missing manifest is reported as missing, not as an unknown provider" {
  _CTS_PROVIDERS_MANIFEST="$BATS_TEST_TMPDIR/absent.yaml"
  run bash -c ". '$SCRIPT_DIR/lib/providers.sh'; _CTS_PROVIDERS_MANIFEST='$_CTS_PROVIDERS_MANIFEST'; provider_lifecycle kind"
  [[ "$output" == *"provider manifest missing or unreadable: $_CTS_PROVIDERS_MANIFEST"* ]]
  [[ "$output" == *unknown ]]
}
