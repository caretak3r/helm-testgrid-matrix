#!/usr/bin/env bash
# Secrets Store CSI Driver live assertion (L3).
# Proves: the driver and the Vault provider run, the release ships one
#         SecretProviderClass for the vault provider, every Running product pod
#         mounted the CSI volume (SecretProviderClassPodStatus mounted=true),
#         and the mounted file, the driver-synced Secret and the env var equal
#         the value in Vault. Helm holds no copy of the value. Values are
#         compared as SHA-256 digests only; the probe never prints, logs or
#         stores a secret value.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR,
#           REPORT_DIR, ARTIFACTS_DIR
# Optional: CSI_DRIVER_NAMESPACE (default kube-system),
#           CSI_VAULT_NAMESPACE (default vault), CSI_VAULT_POD (default vault-0),
#           CSI_VAULT_TOKEN (default root; Vault dev server only),
#           CSI_READY_TIMEOUT_S (default 120)
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
DRIVER_NS="${CSI_DRIVER_NAMESPACE:-kube-system}"
VAULT_NS="${CSI_VAULT_NAMESPACE:-vault}"
VAULT_POD="${CSI_VAULT_POD:-vault-0}"
VAULT_TOKEN_VALUE="${CSI_VAULT_TOKEN:-root}"
READY_TIMEOUT_S="${CSI_READY_TIMEOUT_S:-120}"
CSI_DRIVER_NAME="secrets-store.csi.k8s.io"
TOKEN_ENV="LEDGER_API_TOKEN"
TOKEN_FILE_ENV="LEDGER_API_TOKEN_FILE"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

is_digest() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }

if [ -n "${ARTIFACTS_DIR:-}" ]; then
  EVIDENCE_DIR="${ARTIFACTS_DIR}/secrets-store-csi-live"
elif [ -n "${REPORT_DIR:-}" ]; then
  EVIDENCE_DIR="${REPORT_DIR}/artifacts/secrets-store-csi-live"
else
  fail "ARTIFACTS_DIR and REPORT_DIR are unset; the probe has nowhere to write evidence"
fi
mkdir -p "${EVIDENCE_DIR}"
DIGESTS="${EVIDENCE_DIR}/digests.txt"
: > "${DIGESTS}"

echo "==> CSI driver CRDs and CSIDriver object"
for crd in secretproviderclasses secretproviderclasspodstatuses; do
  served=$(kctl get crd "${crd}.secrets-store.csi.x-k8s.io" \
    -o jsonpath='{range .spec.versions[?(@.served==true)]}{.name}{" "}{end}' 2>/dev/null) \
    || fail "CRD ${crd}.secrets-store.csi.x-k8s.io not found"
  case " ${served} " in
    *" v1 "*) pass "CRD ${crd}.secrets-store.csi.x-k8s.io serves v1 (served: ${served% })" ;;
    *) fail "CRD ${crd}.secrets-store.csi.x-k8s.io does not serve v1 (served: ${served:-none})" ;;
  esac
done
kctl get csidriver "${CSI_DRIVER_NAME}" >/dev/null 2>&1 || fail "CSIDriver ${CSI_DRIVER_NAME} not found"
pass "CSIDriver ${CSI_DRIVER_NAME} registered"

echo "==> Driver and provider DaemonSets are fully ready"
ds_ready() { # <namespace> <label selector> <what>
  local json n bad
  json=$(kctl -n "$1" get daemonset -l "$2" -o json) || fail "cannot list DaemonSets in $1"
  n=$(printf '%s' "${json}" | jq '.items | length')
  [ "${n}" -gt 0 ] || fail "$3 DaemonSet not found in $1 (selector $2)"
  bad=$(printf '%s' "${json}" | jq '[.items[] | select((.status.desiredNumberScheduled // 0) == 0 or .status.numberReady != .status.desiredNumberScheduled)] | length')
  [ "${bad}" = "0" ] || fail "$3 DaemonSet in $1 is not fully ready"
  pass "$3 DaemonSet fully ready in $1"
}
ds_ready "${DRIVER_NS}" "app=secrets-store-csi-driver" "CSI driver"
ds_ready "${VAULT_NS}" "app.kubernetes.io/name=vault-csi-provider" "Vault CSI provider"

echo "==> Product release ships one SecretProviderClass for the vault provider"
SPC_JSON=$(kctl -n "${NS}" get secretproviderclasses.secrets-store.csi.x-k8s.io \
  -l "app.kubernetes.io/instance=${RELEASE}" -o json) || fail "cannot list SecretProviderClasses in ${NS}"
SPC_COUNT=$(printf '%s' "${SPC_JSON}" | jq '.items | length')
[ "${SPC_COUNT}" = "1" ] || fail "expected 1 SecretProviderClass for release ${RELEASE}, found ${SPC_COUNT}"
SPC_NAME=$(printf '%s' "${SPC_JSON}" | jq -r '.items[0].metadata.name')
PROVIDER=$(printf '%s' "${SPC_JSON}" | jq -r '.items[0].spec.provider // empty')
[ "${PROVIDER}" = "vault" ] || fail "SecretProviderClass ${SPC_NAME} provider is '${PROVIDER:-none}', expected vault"
OBJECTS=$(printf '%s' "${SPC_JSON}" | jq -r '.items[0].spec.parameters.objects // empty')
OBJ_NAME=$(printf '%s' "${OBJECTS}" | yq '.[0].objectName // ""')
VAULT_PATH=$(printf '%s' "${OBJECTS}" | yq '.[0].secretPath // ""')
VAULT_FIELD=$(printf '%s' "${OBJECTS}" | yq '.[0].secretKey // ""')
{ [ -n "${OBJ_NAME}" ] && [ -n "${VAULT_PATH}" ] && [ -n "${VAULT_FIELD}" ]; } \
  || fail "SecretProviderClass ${SPC_NAME} objects[0] needs objectName, secretPath and secretKey"
SYNC_NAME=$(printf '%s' "${SPC_JSON}" | jq -r '.items[0].spec.secretObjects[0].secretName // empty')
SYNC_KEY=$(printf '%s' "${SPC_JSON}" | jq -r '.items[0].spec.secretObjects[0].data[0].key // empty')
{ [ -n "${SYNC_NAME}" ] && [ -n "${SYNC_KEY}" ]; } \
  || fail "SecretProviderClass ${SPC_NAME} has no secretObjects[0]; this scenario checks the synced Secret"
pass "SecretProviderClass ${SPC_NAME}: vault ${VAULT_PATH}#${VAULT_FIELD} -> file ${OBJ_NAME}, Secret ${SYNC_NAME}[${SYNC_KEY}]"

echo "==> Expected digest from the Vault KV value"
VAULT_JSON=$(kctl -n "${VAULT_NS}" exec "${VAULT_POD}" -- env "VAULT_TOKEN=${VAULT_TOKEN_VALUE}" \
  vault read -format=json "${VAULT_PATH}") || fail "cannot read ${VAULT_PATH} from Vault pod ${VAULT_NS}/${VAULT_POD}"
EXPECTED_DIGEST=$(printf '%s' "${VAULT_JSON}" | jq -j --arg f "${VAULT_FIELD}" '.data.data[$f] // empty' | sha256_hex)
EMPTY_DIGEST=$(printf '' | sha256_hex)
is_digest "${EXPECTED_DIGEST}" || fail "could not compute the expected digest"
[ "${EXPECTED_DIGEST}" != "${EMPTY_DIGEST}" ] || fail "Vault holds no value at ${VAULT_PATH}#${VAULT_FIELD}"
printf 'expected %s\n' "${EXPECTED_DIGEST}" >> "${DIGESTS}"
echo "expected sha256: ${EXPECTED_DIGEST:0:12}…"

echo "==> Helm release holds no copy of the value"
# The value reaches grep through a file descriptor, not through argv. The
# release text goes to a temp file that is removed at exit.
RELEASE_TXT=$(mktemp)
trap 'rm -f "${RELEASE_TXT}"' EXIT
helm_get() { helm ${KUBE_CONTEXT:+--kube-context "$KUBE_CONTEXT"} -n "${NS}" get "$@" "${RELEASE}"; }
for what in manifest values; do
  case "${what}" in
    manifest) helm_get manifest > "${RELEASE_TXT}" || fail "cannot read helm manifest for ${NS}/${RELEASE}" ;;
    values) helm_get values --all > "${RELEASE_TXT}" || fail "cannot read helm values for ${NS}/${RELEASE}" ;;
  esac
  [ -s "${RELEASE_TXT}" ] || fail "helm ${what} for ${NS}/${RELEASE} is empty"
  if printf '%s' "${VAULT_JSON}" | jq -j --arg f "${VAULT_FIELD}" '.data.data[$f]' | grep -Fqf - "${RELEASE_TXT}"; then
    fail "helm ${what} of release ${RELEASE} holds the Vault value"
  fi
  if [ "${what}" = manifest ] && yq -N 'select(.kind == "Secret") | .metadata.name' "${RELEASE_TXT}" | grep -q .; then
    fail "release ${RELEASE} renders a Secret; the driver must create it"
  fi
done
unset VAULT_JSON
pass "helm manifest and values of ${RELEASE} hold no Secret and no copy of the value"

echo "==> Running product pods mounted the CSI volume and see the value"
kctl -n "${NS}" wait pod -l "app.kubernetes.io/instance=${RELEASE}" --for=condition=Ready --timeout="${READY_TIMEOUT_S}s" >/dev/null \
  || fail "product pods for ${RELEASE} not Ready"
PODS=$(kctl -n "${NS}" get pods -l "app.kubernetes.io/instance=${RELEASE}" \
  --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
[ -n "${PODS}" ] || fail "no Running product pods for release ${RELEASE}"
checked=0
while IFS= read -r pod; do
  [ -n "${pod}" ] || continue
  pod_json=$(kctl -n "${NS}" get pod "${pod}" -o json)
  vol_class=$(printf '%s' "${pod_json}" | jq -r --arg d "${CSI_DRIVER_NAME}" \
    '[.spec.volumes[]? | select(.csi.driver == $d)][0].csi.volumeAttributes.secretProviderClass // empty')
  [ "${vol_class}" = "${SPC_NAME}" ] || fail "pod ${pod}: no ${CSI_DRIVER_NAME} volume for SecretProviderClass ${SPC_NAME} (got '${vol_class:-none}')"
  container=$(printf '%s' "${pod_json}" | jq -r '.spec.containers[0].name')

  # The driver writes one SecretProviderClassPodStatus per mounted pod.
  mounted=""
  deadline=$((SECONDS + READY_TIMEOUT_S))
  while :; do
    mounted=$(kctl -n "${NS}" get secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io -o json \
      | jq -r --arg pod "${pod}" --arg spc "${SPC_NAME}" \
        '[.items[] | select(.status.podName == $pod and .status.secretProviderClassName == $spc and .status.mounted == true)] | length')
    [ "${mounted}" = "1" ] && break
    [ "${SECONDS}" -ge "${deadline}" ] && break
    sleep 3
  done
  [ "${mounted}" = "1" ] || fail "pod ${pod}: no SecretProviderClassPodStatus with mounted=true for ${SPC_NAME}"

  mount_path=$(printf '%s' "${pod_json}" | jq -r --arg d "${CSI_DRIVER_NAME}" \
    '. as $p | [$p.spec.volumes[] | select(.csi.driver == $d) | .name][0] as $v | [$p.spec.containers[0].volumeMounts[] | select(.name == $v)][0].mountPath // empty')
  [ -n "${mount_path}" ] || fail "pod ${pod}: container ${container} does not mount the CSI volume"
  file_digest=$(kctl -n "${NS}" exec "${pod}" -c "${container}" -- sh -c "sha256sum \"${mount_path}/${OBJ_NAME}\"" 2>/dev/null | awk '{print $1}') || file_digest=""
  env_digest=$(kctl -n "${NS}" exec "${pod}" -c "${container}" -- sh -c "printf '%s' \"\$${TOKEN_ENV}\" | sha256sum" 2>/dev/null | awk '{print $1}') || env_digest=""
  env_file_digest=$(kctl -n "${NS}" exec "${pod}" -c "${container}" -- sh -c "sha256sum \"\$${TOKEN_FILE_ENV}\"" 2>/dev/null | awk '{print $1}') || env_file_digest=""
  printf 'pod/%s file %s\npod/%s env %s\n' "${pod}" "${file_digest:-none}" "${pod}" "${env_digest:-none}" >> "${DIGESTS}"
  is_digest "${file_digest}" || fail "pod ${pod}: could not hash ${mount_path}/${OBJ_NAME}"
  is_digest "${env_digest}" || fail "pod ${pod}: could not hash \$${TOKEN_ENV}"
  [ "${file_digest}" = "${EXPECTED_DIGEST}" ] \
    || fail "pod ${pod}: mounted file digest ${file_digest:0:12}… != Vault digest ${EXPECTED_DIGEST:0:12}…"
  [ "${env_file_digest}" = "${EXPECTED_DIGEST}" ] \
    || fail "pod ${pod}: file at \$${TOKEN_FILE_ENV} digest ${env_file_digest:0:12}… != Vault digest ${EXPECTED_DIGEST:0:12}…"
  [ "${env_digest}" = "${EXPECTED_DIGEST}" ] \
    || fail "pod ${pod}: \$${TOKEN_ENV} digest ${env_digest:0:12}… != Vault digest ${EXPECTED_DIGEST:0:12}…"
  pass "pod ${pod}: CSI volume mounted; file and env digests match Vault"
  checked=$((checked + 1))
done <<< "${PODS}"
[ "${checked}" -gt 0 ] || fail "no product pod was checked"

echo "==> Synced Secret ${SYNC_NAME} is owned by the driver, not Helm"
SECRET_JSON=$(kctl -n "${NS}" get secret "${SYNC_NAME}" -o json) || fail "synced Secret ${NS}/${SYNC_NAME} not found"
printf '%s' "${SECRET_JSON}" | jq '{name: .metadata.name, labels: .metadata.labels, ownerReferences: .metadata.ownerReferences, keys: ((.data // {}) | keys)}' \
  > "${EVIDENCE_DIR}/synced-secret-metadata.json"
HELM_OWNER=$(printf '%s' "${SECRET_JSON}" | jq -r '.metadata.annotations["meta.helm.sh/release-name"] // empty')
[ -z "${HELM_OWNER}" ] || fail "Secret ${SYNC_NAME} carries a Helm release annotation; the chart must not render it"
# The driver labels the Secret it creates and sets the pod's owner (the ReplicaSet) as owner.
MANAGED=$(printf '%s' "${SECRET_JSON}" | jq -r '.metadata.labels["secrets-store.csi.k8s.io/managed"] // empty')
[ "${MANAGED}" = "true" ] || fail "Secret ${SYNC_NAME} has no secrets-store.csi.k8s.io/managed=true label; the driver did not create it"
OWNED=$(printf '%s' "${SECRET_JSON}" | jq '[.metadata.ownerReferences[]?] | length')
[ "${OWNED}" -ge 1 ] || fail "Secret ${SYNC_NAME} has no ownerReference; the driver did not tie it to the pods"
SECRET_DIGEST=$(printf '%s' "${SECRET_JSON}" | jq -r --arg k "${SYNC_KEY}" '.data[$k] // empty' | base64 --decode | sha256_hex)
unset SECRET_JSON
printf 'secret/%s %s\n' "${SYNC_NAME}" "${SECRET_DIGEST}" >> "${DIGESTS}"
[ "${SECRET_DIGEST}" = "${EXPECTED_DIGEST}" ] \
  || fail "Secret ${SYNC_NAME}[${SYNC_KEY}] digest ${SECRET_DIGEST:0:12}… != Vault digest ${EXPECTED_DIGEST:0:12}…"
pass "Secret ${SYNC_NAME}[${SYNC_KEY}] digest matches Vault"

echo "Evidence: ${EVIDENCE_DIR}"
pass "Secrets Store CSI Driver mounted the Vault value into ${checked} running product pod(s)"
