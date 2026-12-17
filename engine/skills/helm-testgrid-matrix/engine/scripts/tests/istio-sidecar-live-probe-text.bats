#!/usr/bin/env bats

# istio-sidecar-live.sh must not claim "mTLS confirmed" nor print ASSERTION_DEPTH when the
# proxy stats did not confirm mTLS. The summary block at the end of the probe is run alone.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/istio-sidecar-live.sh"
  SUMMARY="$(mktemp "${BATS_TMPDIR:-/tmp}/istio-live-summary-XXXXXX")"
  { echo 'kctl() { :; }'; sed -n '/^MTLS_NOTE=/,$p' "${PROBE}"; } > "${SUMMARY}"
}

teardown() {
  rm -f "${SUMMARY}"
}

@test "sidecar-live says mTLS was not confirmed and prints no depth line on the WARN path" {
  run env MTLS_CONFIRMED=false NS=sample bash "${SUMMARY}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS: Istio sidecar mesh LIVE integration verified"* ]]
  [[ "${output}" == *"mTLS not confirmed from the istio-proxy stats; the request passed"* ]]
  [[ "${output}" != *"mTLS confirmed via"* ]]
  [[ "${output}" != *"ASSERTION_DEPTH"* ]]
}

@test "sidecar-live prints mTLS confirmed and ASSERTION_DEPTH: L3 on the confirmed path" {
  run env MTLS_CONFIRMED=true NS=sample bash "${SUMMARY}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"mTLS confirmed via istio-proxy stats"* ]]
  [[ "${output}" == *"ASSERTION_DEPTH: L3"* ]]
}
