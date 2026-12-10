#!/usr/bin/env bash
# ExternalDNS live assertion (L3 behavioral).
# Proves: the product Service carries external-dns.alpha.kubernetes.io/hostname,
#         external-dns published that name to the RFC2136 BIND fixture, an
#         in-cluster DNS query for the name returns exactly the Service
#         ClusterIP within a bounded wait, and the TXT ownership record names
#         this owner id and this Service.
# Receives: RELEASE, NAMESPACE, KUBE_CONTEXT, ARTIFACTS_DIR / REPORT_DIR.
# Side effects: one probe pod named edns-probe-<random> in NAMESPACE, deleted
#               on exit. The probe never reads the TSIG secret.
set -euo pipefail

NS="${NAMESPACE:-sample}"
RELEASE="${RELEASE:-sample}"
EDNS_NS="${EXTERNAL_DNS_NAMESPACE:-external-dns}"
EDNS_RELEASE="${EXTERNAL_DNS_RELEASE:-external-dns}"
FIXTURE_NS="${DNS_FIXTURE_NAMESPACE:-dns-fixture}"
DNS_SERVER="${DNS_SERVER:-bind.${FIXTURE_NS}.svc.cluster.local}"
OWNER_ID="${EXTERNAL_DNS_OWNER_ID:-htm-network}"
PROBE_IMAGE="${DNS_PROBE_IMAGE:-registry.k8s.io/e2e-test-images/jessie-dnsutils:1.7}"
TIMEOUT="${EXTERNAL_DNS_PROBE_TIMEOUT:-180}"
INTERVAL="${EXTERNAL_DNS_PROBE_INTERVAL:-5}"
READY_TIMEOUT="${EXTERNAL_DNS_READY_TIMEOUT:-180s}"
ANNOTATION="external-dns.alpha.kubernetes.io/hostname"

EVIDENCE_DIR="${ARTIFACTS_DIR:-${REPORT_DIR:-$(mktemp -d)}}/external-dns"
mkdir -p "$EVIDENCE_DIR"

PROBE_POD="edns-probe-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
PROBE_CREATED=0

kctl() { kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} "$@"; }

cleanup() {
  if [ "$PROBE_CREATED" -eq 1 ]; then
    kctl -n "$NS" delete pod "$PROBE_POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  echo "FAIL: $*" >&2
  # external-dns logs are evidence, but keep only record-level lines and drop
  # anything that could echo configuration or credentials.
  kctl -n "$EDNS_NS" logs -l "app.kubernetes.io/instance=$EDNS_RELEASE" --tail=200 2>/dev/null \
    | grep -iE 'record|change|update|error|rfc2136|adding|removing| RR' \
    | grep -viE 'secret|tsig|password|token|config' \
    > "$EVIDENCE_DIR/external-dns-log-excerpt.txt" || true
  echo "evidence: $EVIDENCE_DIR" >&2
  exit 1
}

echo "==> Locating product Service (app.kubernetes.io/instance=$RELEASE in $NS)"
svc_json=$(kctl -n "$NS" get svc -l "app.kubernetes.io/instance=$RELEASE" -o json 2>/dev/null) \
  || fail "could not list Services in namespace $NS"
printf '%s\n' "$svc_json" > "$EVIDENCE_DIR/services.json"
svc_count=$(jq '.items | length' <<<"$svc_json")
[ "$svc_count" -eq 1 ] || fail "expected exactly 1 product Service for release $RELEASE, found $svc_count"

SVC_NAME=$(jq -r '.items[0].metadata.name' <<<"$svc_json")
HOSTNAME_ANN=$(jq -r --arg a "$ANNOTATION" '.items[0].metadata.annotations[$a] // empty' <<<"$svc_json")
CLUSTER_IP=$(jq -r '.items[0].spec.clusterIP // empty' <<<"$svc_json")
[ -n "$HOSTNAME_ANN" ] || fail "Service $NS/$SVC_NAME has no $ANNOTATION annotation"
# The annotation may list several names; the first one is the probe target.
FQDN=$(cut -d, -f1 <<<"$HOSTNAME_ANN" | tr -d '[:space:]')
FQDN="${FQDN%.}"
[[ "$CLUSTER_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || fail "Service $NS/$SVC_NAME has no IPv4 ClusterIP (got '${CLUSTER_IP:-none}')"
echo "PASS: Service $NS/$SVC_NAME annotated $ANNOTATION=$FQDN (ClusterIP $CLUSTER_IP)"

echo "==> Waiting for external-dns and the DNS fixture"
kctl -n "$EDNS_NS" wait --for=condition=Available deploy -l "app.kubernetes.io/instance=$EDNS_RELEASE" \
  --timeout="$READY_TIMEOUT" >/dev/null 2>&1 || fail "external-dns Deployment not Available in $EDNS_NS"
kctl -n "$FIXTURE_NS" wait --for=condition=Available deploy/bind \
  --timeout="$READY_TIMEOUT" >/dev/null 2>&1 || fail "BIND fixture Deployment not Available in $FIXTURE_NS"
echo "PASS: external-dns and BIND fixture Available"

echo "==> Starting DNS probe pod $NS/$PROBE_POD"
PROBE_CREATED=1
kctl -n "$NS" run "$PROBE_POD" --image="$PROBE_IMAGE" --restart=Never \
  --labels="app.kubernetes.io/part-of=helm-testgrid-matrix,helm-testgrid-matrix/probe=external-dns" \
  --command -- sleep 900 >/dev/null 2>&1 || fail "could not create probe pod $PROBE_POD"
kctl -n "$NS" wait --for=condition=Ready "pod/$PROBE_POD" --timeout="$READY_TIMEOUT" >/dev/null 2>&1 \
  || fail "probe pod $PROBE_POD not Ready"

dig_short() {
  kctl -n "$NS" exec "$PROBE_POD" -- dig +short +norecurse +time=2 +tries=1 "@$DNS_SERVER" "$1" "$2" 2>/dev/null || true
}

echo "==> Querying $DNS_SERVER for $FQDN A (bounded wait ${TIMEOUT}s)"
deadline=$((SECONDS + TIMEOUT))
answer=""
while :; do
  answer=$(dig_short "$FQDN" A | sed '/^[[:space:]]*$/d')
  [ "$answer" = "$CLUSTER_IP" ] && break
  if [ "$SECONDS" -ge "$deadline" ]; then
    printf '%s\n' "$answer" > "$EVIDENCE_DIR/dig-a.txt"
    fail "A $FQDN @$DNS_SERVER = '$(tr '\n' ' ' <<<"$answer" | sed 's/ $//')', want exactly '$CLUSTER_IP' after ${TIMEOUT}s"
  fi
  sleep "$INTERVAL"
done
printf '%s\n' "$answer" > "$EVIDENCE_DIR/dig-a.txt"
echo "PASS: A $FQDN @$DNS_SERVER = $answer (matches Service ClusterIP)"

echo "==> Checking TXT ownership record"
txt_ok=""
: > "$EVIDENCE_DIR/dig-txt.txt"
for name in "a-$FQDN" "$FQDN"; do
  txt=$(dig_short "$name" TXT)
  printf '%s TXT: %s\n' "$name" "$txt" >> "$EVIDENCE_DIR/dig-txt.txt"
  if grep -q 'heritage=external-dns' <<<"$txt" \
    && grep -q "external-dns/owner=$OWNER_ID" <<<"$txt" \
    && grep -q "external-dns/resource=service/$NS/$SVC_NAME" <<<"$txt"; then
    txt_ok="$name"
    break
  fi
done
[ -n "$txt_ok" ] || fail "no TXT ownership record (owner=$OWNER_ID, resource=service/$NS/$SVC_NAME) at a-$FQDN or $FQDN"
echo "PASS: TXT $txt_ok owned by $OWNER_ID for service/$NS/$SVC_NAME"

cat > "$EVIDENCE_DIR/summary.txt" <<SUMMARY
service: $NS/$SVC_NAME
hostname: $FQDN
cluster_ip: $CLUSTER_IP
dns_server: $DNS_SERVER
a_answer: $answer
txt_record: $txt_ok
SUMMARY
echo "PASS: external-dns published $FQDN -> $CLUSTER_IP (evidence: $EVIDENCE_DIR)"
