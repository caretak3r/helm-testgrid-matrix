#!/usr/bin/env bash
# External Secrets Operator live assertion (L3).
# Proves: the ESO CRDs serve external-secrets.io/v1, the product release ships
#         exactly one v1 ExternalSecret bound to a Ready fake-provider store,
#         the ExternalSecret is Ready, ESO (not Helm) owns the target Secret,
#         and every running product pod sees the expected token as env var and
#         as mounted file. Values are compared as SHA-256 digests only; the
#         probe never prints, logs or stores a secret value.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR,
#           REPORT_DIR, ARTIFACTS_DIR
# Optional: ESO_NAMESPACE (default external-secrets),
#           ESO_EXPECTED_VALUES (fixture with the fake provider value),
#           ESO_READY_TIMEOUT_S (default 180)
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
ESO_NS="${ESO_NAMESPACE:-external-secrets}"
EXPECTED_VALUES="${ESO_EXPECTED_VALUES:-${PROJECT_DIR:-$PWD}/chart-test/fixtures/security/external-secrets-values.yaml}"
READY_TIMEOUT_S="${ESO_READY_TIMEOUT_S:-180}"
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
  EVIDENCE_DIR="${ARTIFACTS_DIR}/external-secrets-live"
elif [ -n "${REPORT_DIR:-}" ]; then
  EVIDENCE_DIR="${REPORT_DIR}/artifacts/external-secrets-live"
else
  fail "ARTIFACTS_DIR and REPORT_DIR are unset; the probe has nowhere to write evidence"
fi
mkdir -p "${EVIDENCE_DIR}"
DIGESTS="${EVIDENCE_DIR}/digests.txt"
: > "${DIGESTS}"

echo "==> Expected token digest from fixture"
[ -f "${EXPECTED_VALUES}" ] || fail "expected-values fixture not found: ${EXPECTED_VALUES}"
EXPECTED_KEY=$(yq '.externalSecrets.remoteRef.key // ""' "${EXPECTED_VALUES}")
[ -n "${EXPECTED_KEY}" ] || fail "fixture has no externalSecrets.remoteRef.key"
MATCHES=$(KEY="${EXPECTED_KEY}" yq '[.externalSecrets.secretStore.fake.data[] | select(.key == strenv(KEY))] | length' "${EXPECTED_VALUES}")
[ "${MATCHES}" = "1" ] || fail "fixture must hold exactly one fake entry for the remote key (found ${MATCHES})"
EXPECTED_DIGEST=$(KEY="${EXPECTED_KEY}" yq '.externalSecrets.secretStore.fake.data[] | select(.key == strenv(KEY)) | .value' "${EXPECTED_VALUES}" \
  | tr -d '\n' | sha256_hex)
is_digest "${EXPECTED_DIGEST}" || fail "could not compute the expected digest"
printf 'expected %s\n' "${EXPECTED_DIGEST}" >> "${DIGESTS}"
echo "expected sha256: ${EXPECTED_DIGEST:0:12}…"

echo "==> ESO CRDs serve external-secrets.io/v1"
for crd in externalsecrets secretstores; do
  served=$(kctl get crd "${crd}.external-secrets.io" \
    -o jsonpath='{range .spec.versions[?(@.served==true)]}{.name}{" "}{end}' 2>/dev/null) \
    || fail "CRD ${crd}.external-secrets.io not found"
  case " ${served} " in
    *" v1 "*) pass "CRD ${crd}.external-secrets.io serves v1 (served: ${served% })" ;;
    *) fail "CRD ${crd}.external-secrets.io does not serve v1 (served: ${served:-none})" ;;
  esac
done

echo "==> ESO controller, webhook and cert-controller Available in ${ESO_NS}"
DEPLOYS=$(kctl -n "${ESO_NS}" get deploy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
for suffix in "" "-webhook" "-cert-controller"; do
  name="external-secrets${suffix}"
  printf '%s\n' "${DEPLOYS}" | grep -Fxq "${name}" || fail "deployment ${ESO_NS}/${name} not found"
  kctl -n "${ESO_NS}" wait "deploy/${name}" --for=condition=Available --timeout=120s >/dev/null \
    || fail "deployment ${ESO_NS}/${name} not Available"
done
pass "ESO deployments Available"

echo "==> Product release ships exactly one ExternalSecret"
ES_JSON=$(kctl -n "${NS}" get externalsecrets.external-secrets.io \
  -l "app.kubernetes.io/instance=${RELEASE}" -o json) || fail "cannot list ExternalSecrets in ${NS}"
ES_COUNT=$(printf '%s' "${ES_JSON}" | jq '.items | length')
[ "${ES_COUNT}" = "1" ] || fail "expected 1 ExternalSecret for release ${RELEASE}, found ${ES_COUNT}"
ES_NAME=$(printf '%s' "${ES_JSON}" | jq -r '.items[0].metadata.name')
STORE_NAME=$(printf '%s' "${ES_JSON}" | jq -r '.items[0].spec.secretStoreRef.name // empty')
STORE_KIND=$(printf '%s' "${ES_JSON}" | jq -r '.items[0].spec.secretStoreRef.kind // "SecretStore"')
TARGET=$(printf '%s' "${ES_JSON}" | jq -r '.items[0].spec.target.name // empty')
SECRET_KEY=$(printf '%s' "${ES_JSON}" | jq -r '.items[0].spec.data[0].secretKey // empty')
REMOTE_KEY=$(printf '%s' "${ES_JSON}" | jq -r '.items[0].spec.data[0].remoteRef.key // empty')
[ -n "${STORE_NAME}" ] && [ -n "${TARGET}" ] && [ -n "${SECRET_KEY}" ] \
  || fail "ExternalSecret ${ES_NAME} is missing secretStoreRef.name, target.name or data[0].secretKey"
[ "${STORE_KIND}" = "SecretStore" ] || fail "ExternalSecret ${ES_NAME} uses ${STORE_KIND}; this scenario expects a namespaced SecretStore"
[ "${REMOTE_KEY}" = "${EXPECTED_KEY}" ] || fail "ExternalSecret remoteRef.key '${REMOTE_KEY}' does not match fixture key '${EXPECTED_KEY}'"

# The release manifest must use v1, not the retired v1beta1.
MANIFEST_VERSIONS=$(helm ${KUBE_CONTEXT:+--kube-context "$KUBE_CONTEXT"} -n "${NS}" get manifest "${RELEASE}" \
  | yq -N 'select(.kind == "ExternalSecret" or .kind == "SecretStore") | .kind + "=" + .apiVersion' 2>/dev/null | sort -u) \
  || fail "cannot read helm manifest for ${NS}/${RELEASE}"
printf '%s\n' "${MANIFEST_VERSIONS}" > "${EVIDENCE_DIR}/release-api-versions.txt"
printf '%s\n' "${MANIFEST_VERSIONS}" | grep -Fxq "ExternalSecret=external-secrets.io/v1" \
  || fail "release ${RELEASE} does not render ExternalSecret at external-secrets.io/v1 (got: ${MANIFEST_VERSIONS:-none})"
if printf '%s\n' "${MANIFEST_VERSIONS}" | grep -Fq "external-secrets.io/v1beta1"; then
  fail "release ${RELEASE} renders retired external-secrets.io/v1beta1 objects"
fi
pass "ExternalSecret ${ES_NAME} -> SecretStore ${STORE_NAME} -> Secret ${TARGET}[${SECRET_KEY}] (external-secrets.io/v1)"

echo "==> SecretStore ${STORE_NAME} uses the fake provider and is Ready"
STORE_JSON=$(kctl -n "${NS}" get secretstores.external-secrets.io "${STORE_NAME}" -o json) \
  || fail "SecretStore ${NS}/${STORE_NAME} not found"
printf '%s' "${STORE_JSON}" | jq -e '.spec.provider.fake.data | type == "array" and length > 0' >/dev/null \
  || fail "SecretStore ${STORE_NAME} does not use the fake provider"
printf '%s' "${STORE_JSON}" | jq '{name: .metadata.name, status: .status}' > "${EVIDENCE_DIR}/secretstore-status.json"
STORE_READY=$(printf '%s' "${STORE_JSON}" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status // "Unknown"')
[ "${STORE_READY}" = "True" ] || fail "SecretStore ${STORE_NAME} Ready=${STORE_READY}"
pass "SecretStore ${STORE_NAME} Ready=True"

echo "==> ExternalSecret ${ES_NAME} Ready=True (${READY_TIMEOUT_S}s max)"
deadline=$((SECONDS + READY_TIMEOUT_S))
ES_READY="Unknown"
while :; do
  ES_OBJ=$(kctl -n "${NS}" get externalsecrets.external-secrets.io "${ES_NAME}" -o json 2>/dev/null || echo '{}')
  ES_READY=$(printf '%s' "${ES_OBJ}" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status // "Unknown"')
  [ "${ES_READY}" = "True" ] && break
  [ "${SECONDS}" -ge "${deadline}" ] && break
  sleep 3
done
printf '%s' "${ES_OBJ}" | jq '{name: .metadata.name, apiVersion: .apiVersion, status: .status}' > "${EVIDENCE_DIR}/externalsecret-status.json"
if [ "${ES_READY}" != "True" ]; then
  reason=$(printf '%s' "${ES_OBJ}" | jq -r '[.status.conditions[]? | select(.type == "Ready")][0].reason // "none"')
  fail "ExternalSecret ${ES_NAME} Ready=${ES_READY} (reason: ${reason})"
fi
BINDING=$(printf '%s' "${ES_OBJ}" | jq -r '.status.binding.name // empty')
SYNCED_RV=$(printf '%s' "${ES_OBJ}" | jq -r '.status.syncedResourceVersion // empty')
[ "${BINDING}" = "${TARGET}" ] || fail "ExternalSecret status.binding.name '${BINDING}' != target '${TARGET}'"
[ -n "${SYNCED_RV}" ] || fail "ExternalSecret ${ES_NAME} has no status.syncedResourceVersion"
pass "ExternalSecret ${ES_NAME} Ready=True, bound to Secret ${BINDING}"

echo "==> Target Secret ${TARGET} is owned by ESO, not Helm"
SECRET_JSON=$(kctl -n "${NS}" get secret "${TARGET}" -o json) || fail "target Secret ${NS}/${TARGET} not found"
printf '%s' "${SECRET_JSON}" | jq '{name: .metadata.name, labels: .metadata.labels, ownerReferences: .metadata.ownerReferences, keys: ((.data // {}) | keys)}' \
  > "${EVIDENCE_DIR}/target-secret-metadata.json"
OWNED=$(printf '%s' "${SECRET_JSON}" | jq -r --arg es "${ES_NAME}" \
  '[.metadata.ownerReferences[]? | select(.kind == "ExternalSecret" and .name == $es and .controller == true)] | length')
[ "${OWNED}" = "1" ] || fail "Secret ${TARGET} has no controller ownerReference to ExternalSecret ${ES_NAME}"
HELM_OWNER=$(printf '%s' "${SECRET_JSON}" | jq -r '.metadata.annotations["meta.helm.sh/release-name"] // empty')
[ -z "${HELM_OWNER}" ] || fail "Secret ${TARGET} carries a Helm release annotation; the chart must not render it"
SECRET_DIGEST=$(printf '%s' "${SECRET_JSON}" | jq -r --arg k "${SECRET_KEY}" '.data[$k] // empty' | base64 --decode | sha256_hex)
unset SECRET_JSON
printf 'secret/%s %s\n' "${TARGET}" "${SECRET_DIGEST}" >> "${DIGESTS}"
[ "${SECRET_DIGEST}" = "${EXPECTED_DIGEST}" ] \
  || fail "Secret ${TARGET}[${SECRET_KEY}] digest ${SECRET_DIGEST:0:12}… != expected ${EXPECTED_DIGEST:0:12}…"
pass "Secret ${TARGET}[${SECRET_KEY}] digest matches fixture"

echo "==> Running product pods see the expected token"
kctl -n "${NS}" wait pod -l "app.kubernetes.io/instance=${RELEASE}" --for=condition=Ready --timeout=180s >/dev/null \
  || fail "product pods for ${RELEASE} not Ready"
PODS=$(kctl -n "${NS}" get pods -l "app.kubernetes.io/instance=${RELEASE}" \
  --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
[ -n "${PODS}" ] || fail "no Running product pods for release ${RELEASE}"
checked=0
while IFS= read -r pod; do
  [ -n "${pod}" ] || continue
  container=$(kctl -n "${NS}" get pod "${pod}" -o jsonpath='{.spec.containers[0].name}')
  env_digest=$(kctl -n "${NS}" exec "${pod}" -c "${container}" -- \
    sh -c "printf '%s' \"\$${TOKEN_ENV}\" | sha256sum" 2>/dev/null | awk '{print $1}') || env_digest=""
  file_digest=$(kctl -n "${NS}" exec "${pod}" -c "${container}" -- \
    sh -c "sha256sum \"\$${TOKEN_FILE_ENV}\"" 2>/dev/null | awk '{print $1}') || file_digest=""
  printf 'pod/%s env %s\npod/%s file %s\n' "${pod}" "${env_digest:-none}" "${pod}" "${file_digest:-none}" >> "${DIGESTS}"
  is_digest "${env_digest}" || fail "pod ${pod}: could not hash \$${TOKEN_ENV}"
  is_digest "${file_digest}" || fail "pod ${pod}: could not hash the file at \$${TOKEN_FILE_ENV}"
  [ "${env_digest}" = "${EXPECTED_DIGEST}" ] \
    || fail "pod ${pod}: \$${TOKEN_ENV} digest ${env_digest:0:12}… != expected ${EXPECTED_DIGEST:0:12}…"
  [ "${file_digest}" = "${EXPECTED_DIGEST}" ] \
    || fail "pod ${pod}: mounted token digest ${file_digest:0:12}… != expected ${EXPECTED_DIGEST:0:12}…"
  pass "pod ${pod}: env and mounted token digests match fixture"
  checked=$((checked + 1))
done <<< "${PODS}"
[ "${checked}" -gt 0 ] || fail "no product pod was checked"

echo "Evidence: ${EVIDENCE_DIR}"
pass "External Secrets Operator delivered the fake-provider token to ${checked} running product pod(s)"
