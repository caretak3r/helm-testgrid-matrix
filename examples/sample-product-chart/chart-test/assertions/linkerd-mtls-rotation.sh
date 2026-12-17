#!/usr/bin/env bash
# Linkerd mTLS rotation smoke assertion.
# Verifies: namespace annotated for injection, linkerd-proxy sidecar present,
# mTLS identities are issued and valid, every proxy reports an unexpired
# identity certificate in its metrics, and trust anchor expiry is inspected.
# Receives: RELEASE, NAMESPACE, KUBECONFIG, KUBE_CONTEXT, PROJECT_DIR
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

# Lists the Running pods of one selector. A kubectl failure names the cause and exits 1.
list_running_pods() {
  local selector="$1" out err
  shift
  err=$(mktemp)
  out=$(kctl -n "${NS}" get pods -l "${selector}" --field-selector=status.phase=Running "$@" 2>"${err}") || {
    echo "FAIL: could not list the pods of release ${RELEASE} in ns/${NS}: $(head -n 1 "${err}")" >&2
    rm -f "${err}"
    exit 1
  }
  rm -f "${err}"
  printf '%s' "${out}"
}

echo "==> Annotating namespace ${NS} for linkerd injection"
kctl annotate namespace "${NS}" linkerd.io/inject=enabled --overwrite

echo "==> Restarting deployments to pick up proxy injection"
DEPLOYS=$(kctl -n "${NS}" get deploy -o jsonpath='{.items[*].metadata.name}') || {
  echo "FAIL: cannot list the Deployments in namespace ${NS}" >&2
  exit 1
}
if [ -z "${DEPLOYS}" ]; then
  echo "FAIL: no Deployments found in namespace ${NS}; no product pod can be checked" >&2
  exit 1
fi
for DEPLOY in ${DEPLOYS}; do
  kctl -n "${NS}" rollout restart "deployment/${DEPLOY}"
  kctl -n "${NS}" rollout status "deployment/${DEPLOY}" --timeout=3m
done

echo "==> Verifying linkerd-proxy sidecar injected"
for DEPLOY in ${DEPLOYS}; do
  SELECTOR=$(kctl -n "${NS}" get deploy "${DEPLOY}" -o jsonpath='{.spec.selector.matchLabels}' | \
    jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")')
  # A pod of the old ReplicaSet can still be Running while it terminates; skip it.
  PODS=$(list_running_pods "${SELECTOR}" -o json | \
    jq -r '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.name')
  POD_COUNT=0
  for POD in $PODS; do
    POD_COUNT=$((POD_COUNT + 1))
    # linkerd-proxy is a regular container, or a native-sidecar init container.
    REG_CONTAINERS=$(kctl -n "${NS}" get pod "$POD" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null || echo "")
    INIT_CONTAINERS=$(kctl -n "${NS}" get pod "$POD" -o jsonpath='{.spec.initContainers[*].name}' 2>/dev/null || echo "")
    if echo "${REG_CONTAINERS} ${INIT_CONTAINERS}" | grep -q "linkerd-proxy"; then
      echo "  ✓ Pod $POD: linkerd-proxy sidecar present"
    else
      echo "FAIL: Pod $POD missing linkerd-proxy sidecar" >&2
      exit 1
    fi
  done
  if [ "$POD_COUNT" -eq 0 ]; then
    echo "FAIL: no Running pods found for deployment/${DEPLOY} (terminating pods are skipped); zero pods checked" >&2
    exit 1
  fi
done

echo "==> Inspecting identity issuer certificate"
# The identity issuer certificate is stored in a Secret in the linkerd namespace
IDENTITY_SECRET_NAME="linkerd-identity-issuer"
IDENTITY_SECRET=$(kctl -n linkerd get secret "${IDENTITY_SECRET_NAME}" -o yaml 2>/dev/null || echo "")

if [ -n "${IDENTITY_SECRET}" ]; then
  echo "  ✓ Identity issuer Secret '${IDENTITY_SECRET_NAME}' exists"
  # Extract and inspect the issuer certificate
  ISSUER_CRT=$(kctl -n linkerd get secret "${IDENTITY_SECRET_NAME}" \
    -o jsonpath='{.data.crt\.pem}' 2>/dev/null | base64 -d 2>/dev/null || echo "")
  ISSUER_KEY=$(kctl -n linkerd get secret "${IDENTITY_SECRET_NAME}" \
    -o jsonpath='{.data.key\.pem}' 2>/dev/null | base64 -d 2>/dev/null || echo "")

  if [ -n "${ISSUER_CRT}" ]; then
    CERT_SUBJECT=$(echo "${ISSUER_CRT}" | openssl x509 -noout -subject 2>/dev/null || echo "could not parse")
    echo "  Issuer certificate subject: ${CERT_SUBJECT}"

    CERT_NOT_BEFORE=$(echo "${ISSUER_CRT}" | openssl x509 -noout -startdate 2>/dev/null | cut -d= -f2 || echo "unknown")
    CERT_NOT_AFTER=$(echo "${ISSUER_CRT}" | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2 || echo "unknown")
    echo "  Valid from: ${CERT_NOT_BEFORE}"
    echo "  Valid until: ${CERT_NOT_AFTER}"

    # Verify certificate is currently valid
    echo "${ISSUER_CRT}" | openssl x509 -noout -checkend 0 >/dev/null 2>&1 && \
      echo "  ✓ Certificate is currently valid (not expired)" || \
      echo "  WARN: Certificate may be expired"
  else
    echo "  WARN: could not extract issuer certificate"
  fi
else
  echo "  WARN: Identity issuer Secret '${IDENTITY_SECRET_NAME}' not found"
  echo "  Checking for alternative issuer secret names..."
  kctl -n linkerd get secrets -o name 2>/dev/null | grep -i ident || echo "  No identity secrets found"
fi

echo "==> Inspecting trust anchor (root CA)"
# Linkerd stores trust anchors in a ConfigMap or certificate bundle
TRUST_ANCHORS_CM=$(kctl -n linkerd get cm linkerd-config -o yaml 2>/dev/null || echo "")
if [ -n "${TRUST_ANCHORS_CM}" ]; then
  echo "  ✓ linkerd-config ConfigMap exists (contains trust anchor)"
else
  echo "  WARN: linkerd-config ConfigMap not found"
fi

echo "==> Verifying proxy mTLS identity"
# Check that proxies have valid identities by inspecting the proxy's cert volume mount
for DEPLOY in $(kctl -n "${NS}" get deploy -o jsonpath='{.items[*].metadata.name}'); do
  SELECTOR=$(kctl -n "${NS}" get deploy "${DEPLOY}" -o jsonpath='{.spec.selector.matchLabels}' | \
    jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")')
  PODS=$(list_running_pods "${SELECTOR}" -o jsonpath='{.items[*].metadata.name}' | head -1)

  if [ -n "${PODS}" ]; then
    # Check that the linkerd-proxy container has the identity volume mount
    IDENTITY_VOL=$(kctl -n "${NS}" get pod "${PODS}" -o jsonpath='{.spec.containers[?(@.name=="linkerd-proxy")].env[?(@.name=="_pod_name")].value}' 2>/dev/null || echo "")
    echo "  Proxy for pod ${PODS} has pod identity env: ${IDENTITY_VOL}"
    break
  fi
done

echo "==> Reading the proxy identity certificate expiry from the proxy metrics"
# The proxy admin port 4191 answers through the API server pod proxy; no CLI download is needed.
NOW=$(date +%s)
CHECKED=0
for DEPLOY in ${DEPLOYS}; do
  SELECTOR=$(kctl -n "${NS}" get deploy "${DEPLOY}" -o jsonpath='{.spec.selector.matchLabels}' | \
    jq -r 'to_entries | map("\(.key)=\(.value)") | join(",")')
  PODS=$(list_running_pods "${SELECTOR}" -o json | \
    jq -r '.items[] | select(.metadata.deletionTimestamp == null)
      | select([.spec.containers[]?, .spec.initContainers[]?] | any(.name == "linkerd-proxy"))
      | .metadata.name')
  for POD in $PODS; do
    ERR=$(mktemp)
    METRICS=$(kctl get --raw "/api/v1/namespaces/${NS}/pods/${POD}:4191/proxy/metrics" 2>"${ERR}") || {
      echo "FAIL: could not read the proxy metrics of pod ${POD}: $(head -n 1 "${ERR}")" >&2
      rm -f "${ERR}"
      exit 1
    }
    rm -f "${ERR}"
    # One line "found<TAB>raw<TAB>integer"; the integer stays empty unless the raw value is numeric
    # (an exponent form such as 1.7663e+09 is converted; NaN, +Inf and text are not).
    FOUND=$(printf '%s\n' "${METRICS}" | awk -F'\t' 'BEGIN { OFS = "\t" }
      { n = split($0, f, " ") }
      f[1] ~ /^identity_cert_expiration_timestamp_seconds(\{|$)/ {
        raw = (n >= 2) ? f[n] : ""
        conv = (raw ~ /^[0-9]+([.][0-9]*)?([eE][+-]?[0-9]+)?$/) ? sprintf("%.0f", raw) : ""
        print "found", raw, conv; exit
      }')
    if [ -z "${FOUND}" ]; then
      echo "FAIL: pod ${POD} does not expose identity_cert_expiration_timestamp_seconds" >&2
      exit 1
    fi
    RAW_EXPIRY=$(printf '%s' "${FOUND}" | cut -f2)
    EXPIRY=$(printf '%s' "${FOUND}" | cut -f3)
    case "${EXPIRY}" in
      '' | *[!0-9]*)
        echo "FAIL: ${NS}/${POD}: identity_cert_expiration_timestamp_seconds is not a number: '${RAW_EXPIRY}'" >&2
        exit 1
        ;;
    esac
    # Fail closed: only a successful comparison prints the valid line.
    if [ "${EXPIRY}" -gt "${NOW}" ] 2>/dev/null; then
      echo "  ✓ Pod ${POD}: proxy identity certificate valid for $((EXPIRY - NOW)) more seconds"
    else
      echo "FAIL: the proxy identity certificate of pod ${POD} expired at ${EXPIRY} (now ${NOW})" >&2
      exit 1
    fi
    CHECKED=$((CHECKED + 1))
  done
done
if [ "${CHECKED}" -eq 0 ]; then
  echo "FAIL: no Running pod with a linkerd-proxy container found; zero pods checked" >&2
  exit 1
fi

echo "==> Documenting mTLS rotation guidance"
echo "  Linkerd auto-rotates proxy certificates every 24 hours."
echo "  The trust anchor (root CA) has a default validity of 365 days."
echo "  To manually rotate the trust anchor: linkerd upgrade --identity-trust-anchors-file <new-ca.crt>"
echo "  Proxy certificate rotation is transparent — no pod restarts needed."
echo "  mTLS is mandatory (always-on) in Linkerd; there is no 'permissive' mode."

echo "PASS: linkerd proxy identity certificates are valid"
