#!/usr/bin/env bats

# istio-sidecar-live.sh must not claim "mTLS confirmed" nor print ASSERTION_DEPTH on its
# conditional PASS path. The final summary block is the only code that prints those lines.

setup() {
  ROOT_DIR="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${ROOT_DIR}/examples/sample-product-chart/chart-test/assertions/istio-sidecar-live.sh"
}

@test "sidecar-live prints the mTLS-confirmed summary and the depth line only when confirmed" {
  local tail_block
  tail_block="$(sed -n '/^echo "PASS: Istio sidecar mesh LIVE/,$p' "${PROBE}")"
  # The confirmed line and the depth line sit inside the MTLS_CONFIRMED=true branch.
  run awk '/^if \[ "\$\{MTLS_CONFIRMED:-false\}" = "true" \]; then$/ {in_if=1}
           /^else$/ {in_if=0; in_else=1}
           /^fi$/ {in_if=0; in_else=0}
           /mTLS confirmed via istio-proxy stats/ && !in_if {bad=1}
           /ASSERTION_DEPTH/ && !in_if {bad=1}
           END {exit bad}' <<<"${tail_block}"
  [ "${status}" -eq 0 ]
  [[ "${tail_block}" == *"mTLS not confirmed from the istio-proxy stats; the request passed"* ]]
}
