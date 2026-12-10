#!/usr/bin/env bats
# Hermetic tests for chart-test/assertions/external-secrets-live.sh.
# kubectl and helm are stubbed; yq and jq are real. Each stub reads STUB_*
# variables so one test can break exactly one piece of evidence.

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/external-secrets-live.sh"
  FIXTURE="${REPO_ROOT}/examples/sample-product-chart/chart-test/fixtures/security/external-secrets-values.yaml"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  mkdir -p "${STUB_DIR}" "${WORK_DIR}/report/artifacts"
  export PATH="${STUB_DIR}:${PATH}"

  TOKEN=$(yq '.externalSecrets.secretStore.fake.data[0].value' "${FIXTURE}")
  export STUB_SECRET_VALUE="${TOKEN}"
  export STUB_POD_ENV_VALUE="${TOKEN}"
  export STUB_POD_FILE_VALUE="${TOKEN}"
  export STUB_ES_READY=True
  export STUB_STORE_READY=True
  export STUB_ES_COUNT=1
  export STUB_OWNER_KIND=ExternalSecret
  export STUB_HELM_ANNOTATION=""
  export STUB_ES_API=external-secrets.io/v1
  export STUB_CRD_SERVED="v1"
  export STUB_PODS="sample-ledger-api-7d9f-abcde"

  cat > "${STUB_DIR}/sha256" <<'STUB'
#!/usr/bin/env bash
if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi
STUB

  cat > "${STUB_DIR}/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
args=" $* "
here="$(dirname "$0")"
case "${args}" in
  *" get crd "*)
    printf '%s ' ${STUB_CRD_SERVED}
    ;;
  *" get deploy "*)
    printf 'external-secrets\nexternal-secrets-webhook\nexternal-secrets-cert-controller\n'
    ;;
  *" wait "*)
    exit 0
    ;;
  *" get externalsecrets.external-secrets.io -l "*)
    if [ "${STUB_ES_COUNT}" = "0" ]; then printf '{"items":[]}\n'; exit 0; fi
    printf '{"items":[{"metadata":{"name":"sample-ledger-api-api-token"},"spec":{"secretStoreRef":{"name":"sample-ledger-api-store","kind":"SecretStore"},"target":{"name":"sample-ledger-api-api-token"},"data":[{"secretKey":"api-token","remoteRef":{"key":"/ledger/api-token"}}]}}]}\n'
    ;;
  *" get externalsecrets.external-secrets.io "*)
    printf '{"apiVersion":"%s","metadata":{"name":"sample-ledger-api-api-token"},"status":{"binding":{"name":"sample-ledger-api-api-token"},"syncedResourceVersion":"1-abc","conditions":[{"type":"Ready","status":"%s","reason":"SecretSynced"}]}}\n' \
      "${STUB_ES_API}" "${STUB_ES_READY}"
    ;;
  *" get secretstores.external-secrets.io "*)
    printf '{"metadata":{"name":"sample-ledger-api-store"},"spec":{"provider":{"fake":{"data":[{"key":"/ledger/api-token","value":"redacted"}]}}},"status":{"conditions":[{"type":"Ready","status":"%s"}]}}\n' \
      "${STUB_STORE_READY}"
    ;;
  *" get secret "*)
    encoded=$(printf '%s' "${STUB_SECRET_VALUE}" | base64 | tr -d '\n')
    annotations='{}'
    [ -z "${STUB_HELM_ANNOTATION}" ] || annotations="{\"meta.helm.sh/release-name\":\"${STUB_HELM_ANNOTATION}\"}"
    printf '{"metadata":{"name":"sample-ledger-api-api-token","annotations":%s,"ownerReferences":[{"kind":"%s","name":"sample-ledger-api-api-token","controller":true}]},"data":{"api-token":"%s"}}\n' \
      "${annotations}" "${STUB_OWNER_KIND}" "${encoded}"
    ;;
  *" get pods "*)
    [ -z "${STUB_PODS}" ] || printf '%s\n' "${STUB_PODS}"
    ;;
  *" get pod "*)
    printf 'ledger-api'
    ;;
  *" exec "*"LEDGER_API_TOKEN_FILE"*)
    printf '%s' "${STUB_POD_FILE_VALUE}" | "${here}/sha256" | awk '{print $1 "  /etc/ledger/secrets/api-token"}'
    ;;
  *" exec "*"LEDGER_API_TOKEN"*)
    printf '%s' "${STUB_POD_ENV_VALUE}" | "${here}/sha256" | awk '{print $1 "  -"}'
    ;;
  *)
    echo "kubectl stub: unexpected args:${args}" >&2
    exit 2
    ;;
esac
STUB

  cat > "${STUB_DIR}/helm" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case " $* " in
  *" get manifest "*)
    printf -- '---\napiVersion: %s\nkind: SecretStore\nmetadata:\n  name: sample-ledger-api-store\n' "${STUB_ES_API}"
    printf -- '---\napiVersion: %s\nkind: ExternalSecret\nmetadata:\n  name: sample-ledger-api-api-token\n' "${STUB_ES_API}"
    printf -- '---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: sample-ledger-api\n'
    ;;
  *) echo "helm stub: unexpected args: $*" >&2; exit 2 ;;
esac
STUB
  chmod +x "${STUB_DIR}"/*
}

teardown() {
  rm -rf "${WORK_DIR}"
}

run_probe() {
  run env RELEASE=sample NAMESPACE=sample KUBE_CONTEXT=kind-test \
    PROJECT_DIR="${REPO_ROOT}/examples/sample-product-chart" \
    REPORT_DIR="${WORK_DIR}/report" ARTIFACTS_DIR="${WORK_DIR}/report/artifacts" \
    ESO_READY_TIMEOUT_S=0 bash "${PROBE}"
}

assert_value_never_leaks() {
  local leaks
  leaks=$(printf '%s\n' "${output}" | grep -cF "${TOKEN}" || true)
  [ "${leaks}" -eq 0 ]
  leaks=$(grep -rlF "${TOKEN}" "${WORK_DIR}/report" | wc -l | tr -d ' ')
  [ "${leaks}" -eq 0 ]
}

@test "PASS when ExternalSecret is Ready and pod env and file digests match the fixture" {
  run_probe
  [ "${status}" -eq 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^PASS: pod sample-ledger-api-7d9f-abcde: env and mounted token digests match fixture$')" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^PASS: External Secrets Operator delivered the fake-provider token to 1 running product pod(s)$')" -eq 1 ]
  [ "$(grep -c '^pod/sample-ledger-api-7d9f-abcde ' "${WORK_DIR}/report/artifacts/external-secrets-live/digests.txt")" -eq 2 ]
  [ -s "${WORK_DIR}/report/artifacts/external-secrets-live/externalsecret-status.json" ]
  [ "$(jq -r '.keys[0]' "${WORK_DIR}/report/artifacts/external-secrets-live/target-secret-metadata.json")" = "api-token" ]
  assert_value_never_leaks
}

@test "FAIL when the ExternalSecret never becomes Ready" {
  export STUB_ES_READY=False
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: ExternalSecret sample-ledger-api-api-token Ready=False')" -eq 1 ]
  assert_value_never_leaks
}

@test "FAIL when the SecretStore is not Ready" {
  export STUB_STORE_READY=False
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: SecretStore sample-ledger-api-store Ready=False')" -eq 1 ]
}

@test "FAIL when the pod env var holds a different value" {
  export STUB_POD_ENV_VALUE="stale-token"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'LEDGER_API_TOKEN digest .* != expected')" -eq 1 ]
  assert_value_never_leaks
}

@test "FAIL when the mounted token file holds a different value" {
  export STUB_POD_FILE_VALUE="stale-token"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'mounted token digest .* != expected')" -eq 1 ]
}

@test "FAIL when the target Secret holds a different value" {
  export STUB_SECRET_VALUE="wrong-token"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: Secret sample-ledger-api-api-token\[api-token\] digest')" -eq 1 ]
}

@test "FAIL when the target Secret is not owned by the ExternalSecret" {
  export STUB_OWNER_KIND=Deployment
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'has no controller ownerReference to ExternalSecret')" -eq 1 ]
}

@test "FAIL when Helm rendered the target Secret" {
  export STUB_HELM_ANNOTATION=sample
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'carries a Helm release annotation')" -eq 1 ]
}

@test "FAIL when the release renders retired external-secrets.io/v1beta1" {
  export STUB_ES_API=external-secrets.io/v1beta1
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'does not render ExternalSecret at external-secrets.io/v1')" -eq 1 ]
}

@test "FAIL when the ESO CRDs do not serve v1" {
  export STUB_CRD_SERVED="v1beta1"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'does not serve v1')" -eq 1 ]
}

@test "FAIL when the release ships no ExternalSecret" {
  export STUB_ES_COUNT=0
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'expected 1 ExternalSecret for release sample, found 0')" -eq 1 ]
}

@test "FAIL when no product pod is Running" {
  export STUB_PODS=""
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'no Running product pods for release sample')" -eq 1 ]
}

@test "FAIL when no evidence directory is provided" {
  run env -u REPORT_DIR -u ARTIFACTS_DIR RELEASE=sample NAMESPACE=sample \
    PROJECT_DIR="${REPO_ROOT}/examples/sample-product-chart" bash "${PROBE}"
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'nowhere to write evidence')" -eq 1 ]
}
