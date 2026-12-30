#!/usr/bin/env bats
# Hermetic tests for chart-test/assertions/secrets-store-csi-live.sh.
# kubectl and helm are stubbed; yq and jq are real. Each stub reads STUB_*
# variables so one test can break exactly one piece of evidence.
# PROBE_PATH points the suite at a mutated copy of the probe (mutation runs).

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  PROBE="${PROBE_PATH:-${REPO_ROOT}/examples/sample-product-chart/chart-test/assertions/secrets-store-csi-live.sh}"
  WORK_DIR=$(mktemp -d)
  STUB_DIR="${WORK_DIR}/bin"
  mkdir -p "${STUB_DIR}" "${WORK_DIR}/report/artifacts"
  export PATH="${STUB_DIR}:${PATH}"

  TOKEN="htm-test-token-9d2f4c7a"
  export STUB_VAULT_VALUE="${TOKEN}"
  export STUB_SECRET_VALUE="${TOKEN}"
  export STUB_POD_FILE_VALUE="${TOKEN}"
  export STUB_POD_ENVFILE_VALUE="${TOKEN}"
  export STUB_POD_ENV_VALUE="${TOKEN}"
  export STUB_CRD_SERVED="v1 v1alpha1"
  export STUB_CSIDRIVER=present
  export STUB_DRIVER_READY=1
  export STUB_PROVIDER_COUNT=1
  export STUB_SPC_COUNT=1
  export STUB_SPC_PROVIDER=vault
  export STUB_SPC_SYNC=yes
  export STUB_VOL_CLASS=sample-ledger-api-vault
  export STUB_MOUNTED=true
  export STUB_MANAGED=true
  export STUB_OWNER=yes
  export STUB_HELM_ANNOTATION=""
  export STUB_HELM_LEAK=no
  export STUB_HELM_SECRET=no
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
  *" get csidriver "*)
    [ "${STUB_CSIDRIVER}" = present ] || exit 1
    ;;
  *" get daemonset -l app=secrets-store-csi-driver "*)
    printf '{"items":[{"status":{"desiredNumberScheduled":1,"numberReady":%s}}]}\n' "${STUB_DRIVER_READY}"
    ;;
  *" get daemonset -l app.kubernetes.io/name=vault-csi-provider "*)
    if [ "${STUB_PROVIDER_COUNT}" = "0" ]; then printf '{"items":[]}\n'; exit 0; fi
    printf '{"items":[{"status":{"desiredNumberScheduled":1,"numberReady":1}}]}\n'
    ;;
  *" get secretproviderclasses.secrets-store.csi.x-k8s.io "*)
    if [ "${STUB_SPC_COUNT}" = "0" ]; then printf '{"items":[]}\n'; exit 0; fi
    sync='"secretObjects":[{"secretName":"sample-ledger-api-api-token","type":"Opaque","data":[{"objectName":"api-token","key":"api-token"}]}],'
    [ "${STUB_SPC_SYNC}" = yes ] || sync=''
    objects=$'- objectName: "api-token"\n  secretPath: "secret/data/ledger/api-token"\n  secretKey: "token"\n'
    jq -n --arg p "${STUB_SPC_PROVIDER}" --arg o "${objects}" --argjson sync "{${sync%,}}" \
      '{items:[{metadata:{name:"sample-ledger-api-vault"},spec:({provider:$p,parameters:{objects:$o}} + $sync)}]}'
    ;;
  *" exec vault-0 "*)
    jq -n --arg v "${STUB_VAULT_VALUE}" '{data:{data:{token:$v}}}'
    ;;
  *" wait "*)
    exit 0
    ;;
  *" get pods "*)
    [ -z "${STUB_PODS}" ] || printf '%s\n' "${STUB_PODS}"
    ;;
  *" get secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io "*)
    jq -n --argjson m "${STUB_MOUNTED}" \
      '{items:[{status:{podName:"sample-ledger-api-7d9f-abcde",secretProviderClassName:"sample-ledger-api-vault",mounted:$m}}]}'
    ;;
  *" get pod "*)
    jq -n --arg c "${STUB_VOL_CLASS}" \
      '{spec:{containers:[{name:"ledger-api",volumeMounts:[{name:"api-token",mountPath:"/etc/ledger/secrets"}]}],
         volumes:[{name:"api-token",csi:{driver:"secrets-store.csi.k8s.io",volumeAttributes:{secretProviderClass:$c}}}]}}'
    ;;
  *" get secret "*)
    jq -n --arg v "$(printf '%s' "${STUB_SECRET_VALUE}" | base64 | tr -d '\n')" --arg m "${STUB_MANAGED}" \
      --arg own "${STUB_OWNER}" --arg h "${STUB_HELM_ANNOTATION}" \
      '{metadata:({name:"sample-ledger-api-api-token",labels:(if $m == "true" then {"secrets-store.csi.k8s.io/managed":"true"} else {} end),
         annotations:(if $h == "" then {} else {"meta.helm.sh/release-name":$h} end)}
         + (if $own == "yes" then {ownerReferences:[{kind:"ReplicaSet",name:"sample-ledger-api-7d9f"}]} else {} end)),
        data:{"api-token":$v}}'
    ;;
  *" exec "*"LEDGER_API_TOKEN_FILE"*)
    printf '%s' "${STUB_POD_ENVFILE_VALUE}" | "${here}/sha256" | awk '{print $1 "  /etc/ledger/secrets/api-token"}'
    ;;
  *" exec "*"LEDGER_API_TOKEN"*)
    printf '%s' "${STUB_POD_ENV_VALUE}" | "${here}/sha256" | awk '{print $1 "  -"}'
    ;;
  *" exec "*"/etc/ledger/secrets/api-token"*)
    printf '%s' "${STUB_POD_FILE_VALUE}" | "${here}/sha256" | awk '{print $1 "  /etc/ledger/secrets/api-token"}'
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
leak=""
[ "${STUB_HELM_LEAK}" = no ] || leak="${STUB_VAULT_VALUE}"
case " $* " in
  *" get manifest "*)
    printf -- '---\napiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: sample-ledger-api\n  annotations: {note: "%s"}\n' "${leak}"
    [ "${STUB_HELM_SECRET}" = no ] || printf -- '---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: oops\n'
    ;;
  *" get values --all "*)
    printf 'csiSecrets:\n  enabled: true\nnote: "%s"\n' "${leak}"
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
    CSI_READY_TIMEOUT_S=0 bash "${PROBE}"
}

assert_value_never_leaks() {
  local leaks
  leaks=$(printf '%s\n' "${output}" | grep -cF "${TOKEN}" || true)
  [ "${leaks}" -eq 0 ]
  leaks=$(grep -rlF "${TOKEN}" "${WORK_DIR}/report" | wc -l | tr -d ' ')
  [ "${leaks}" -eq 0 ]
}

@test "PASS when the volume is mounted and file, Secret and env equal the Vault value" {
  run_probe
  [ "${status}" -eq 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^PASS: pod sample-ledger-api-7d9f-abcde: CSI volume mounted; file and env digests match Vault$')" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^PASS: Secrets Store CSI Driver mounted the Vault value into 1 running product pod(s)$')" -eq 1 ]
  [ "$(grep -c '^pod/sample-ledger-api-7d9f-abcde ' "${WORK_DIR}/report/artifacts/secrets-store-csi-live/digests.txt")" -eq 2 ]
  [ "$(jq -r '.keys[0]' "${WORK_DIR}/report/artifacts/secrets-store-csi-live/synced-secret-metadata.json")" = "api-token" ]
  assert_value_never_leaks
}

@test "FAIL when the SecretProviderClass pod status says the volume is not mounted" {
  export STUB_MOUNTED=false
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: pod sample-ledger-api-7d9f-abcde: no SecretProviderClassPodStatus with mounted=true')" -eq 1 ]
}

@test "FAIL when the pod has no CSI volume for the SecretProviderClass" {
  export STUB_VOL_CLASS=other-class
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c "FAIL: pod sample-ledger-api-7d9f-abcde: no secrets-store.csi.k8s.io volume for SecretProviderClass sample-ledger-api-vault (got 'other-class')")" -eq 1 ]
}

@test "FAIL when the mounted file holds a different value" {
  export STUB_POD_FILE_VALUE="stale-token"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'mounted file digest .* != Vault digest')" -eq 1 ]
  assert_value_never_leaks
}

@test "FAIL when the file named by LEDGER_API_TOKEN_FILE holds a different value" {
  export STUB_POD_ENVFILE_VALUE="stale-token"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'LEDGER_API_TOKEN_FILE digest .* != Vault digest')" -eq 1 ]
}

@test "FAIL when the env var holds a different value" {
  export STUB_POD_ENV_VALUE="stale-token"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'LEDGER_API_TOKEN digest .* != Vault digest')" -eq 1 ]
  assert_value_never_leaks
}

@test "FAIL when the synced Secret holds a different value" {
  export STUB_SECRET_VALUE="wrong-token"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'Secret sample-ledger-api-api-token\[api-token\] digest .* != Vault digest')" -eq 1 ]
  assert_value_never_leaks
}

@test "FAIL when the Secret was not created by the driver" {
  export STUB_MANAGED=false
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'has no secrets-store.csi.k8s.io/managed=true label')" -eq 1 ]
}

@test "FAIL when the synced Secret has no owner reference" {
  export STUB_OWNER=no
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'has no ownerReference')" -eq 1 ]
}

@test "FAIL when the synced Secret carries a Helm release annotation" {
  export STUB_HELM_ANNOTATION=sample
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'carries a Helm release annotation')" -eq 1 ]
}

@test "FAIL when Vault holds no value" {
  export STUB_VAULT_VALUE=""
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: Vault holds no value at secret/data/ledger/api-token#token')" -eq 1 ]
}

@test "FAIL when the Helm manifest holds the Vault value" {
  export STUB_HELM_LEAK=yes
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: helm manifest of release sample holds the Vault value')" -eq 1 ]
  assert_value_never_leaks
}

@test "FAIL when the chart renders a Secret" {
  export STUB_HELM_SECRET=yes
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: release sample renders a Secret; the driver must create it')" -eq 1 ]
}

@test "FAIL when the SecretProviderClass has no secretObjects" {
  export STUB_SPC_SYNC=no
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'has no secretObjects\[0\]')" -eq 1 ]
}

@test "FAIL when the SecretProviderClass uses another provider" {
  export STUB_SPC_PROVIDER=aws
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c "provider is 'aws', expected vault")" -eq 1 ]
}

@test "FAIL when the release has no SecretProviderClass" {
  export STUB_SPC_COUNT=0
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'expected 1 SecretProviderClass for release sample, found 0')" -eq 1 ]
}

@test "FAIL when the driver DaemonSet is not fully ready" {
  export STUB_DRIVER_READY=0
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: CSI driver DaemonSet in kube-system is not fully ready')" -eq 1 ]
}

@test "FAIL when the Vault provider DaemonSet is missing" {
  export STUB_PROVIDER_COUNT=0
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: Vault CSI provider DaemonSet not found in vault')" -eq 1 ]
}

@test "FAIL when the CSIDriver object is missing or the CRD does not serve v1" {
  export STUB_CSIDRIVER=absent
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: CSIDriver secrets-store.csi.k8s.io not found')" -eq 1 ]
  export STUB_CSIDRIVER=present STUB_CRD_SERVED="v1alpha1"
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'does not serve v1')" -eq 1 ]
}

@test "FAIL when no product pod is Running" {
  export STUB_PODS=""
  run_probe
  [ "${status}" -ne 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'FAIL: no Running product pods for release sample')" -eq 1 ]
}
