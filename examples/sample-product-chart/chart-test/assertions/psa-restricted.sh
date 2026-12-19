#!/usr/bin/env bash
# Check the admitted ledger-api Pod and its writable document root.
set -euo pipefail
: "${RELEASE:?}" "${NAMESPACE:?}" "${KUBE_CONTEXT:?}"
fail() { echo "FAIL: $*" >&2; exit 1; }
kctl() { kubectl --context "$KUBE_CONTEXT" "$@"; }

kctl get namespace "$NAMESPACE" -o json |
  jq -e '.metadata.labels["pod-security.kubernetes.io/enforce"] == "restricted"' >/dev/null \
  || fail "namespace $NAMESPACE lacks the Restricted enforcement label"

# A label alone cannot prove admission is active. Submit a Pod without the
# required security context and require a specific denial, never a generic error.
if denial=$(kctl -n "$NAMESPACE" run "psa-check-$$" --restart=Never --image=busybox:1.36 --dry-run=server 2>&1); then
  fail "admission accepted the noncompliant dry-run Pod"
fi
[[ "$denial" == *'violates PodSecurity "restricted:'* ]] \
  || fail "dry run did not return a Restricted Pod Security denial"

# This chart runs one replica. The Service must return the file from that Pod.
pod=$(kctl -n "$NAMESPACE" get pods -l "app.kubernetes.io/instance=$RELEASE" -o json |
  jq -er '
    .items | map(select(.metadata.deletionTimestamp == null)) | select(length == 1) | .[0] |
    select(.status.phase == "Running" and any(.status.conditions[]?; .type == "Ready" and .status == "True")) |
    select(.spec.securityContext.runAsNonRoot == true and .spec.securityContext.seccompProfile.type == "RuntimeDefault") |
    select(any(.spec.volumes[]?; .name == "www" and (.emptyDir | type == "object"))) |
    select(any(.spec.containers[]?;
      .name == "ledger-api" and .securityContext.readOnlyRootFilesystem == true and
      .securityContext.runAsNonRoot != false and
      (.securityContext.seccompProfile == null or .securityContext.seccompProfile.type == "RuntimeDefault") and
      .securityContext.allowPrivilegeEscalation == false and .securityContext.capabilities.drop == ["ALL"] and
      any(.volumeMounts[]?; .name == "www" and .mountPath == "/www" and .readOnly != true))) |
    .metadata.name | select(type == "string" and length > 0)
  ') || fail "expected one Ready ledger-api Pod with restricted settings and a writable /www emptyDir"

# Use the existing BusyBox container. An unconfigured curl Pod would violate PSA.
token="psa-$$-$RANDOM"
body=$(kctl -n "$NAMESPACE" exec -i "$pod" -c ledger-api -- sh -es -- "$RELEASE.$NAMESPACE.svc" "$token" <<'PROBE'
grep -Eq '^[^ ]+ / [^ ]+ ro(,| )' /proc/mounts || { echo "Root mount is not read-only" >&2; exit 1; }
file=$(mktemp /www/psa-XXXXXX) || { echo "Cannot create an emptyDir file" >&2; exit 1; }
trap 'rm -f "$file"' EXIT
printf '%s' "$2" > "$file"
wget -T 10 -qO- "http://$1/${file##*/}" || { echo "HTTP GET failed" >&2; exit 1; }
PROBE
) || fail "$pod failed the read-only root, emptyDir write or HTTP check"
[ "$body" = "$token" ] || fail "the Service did not return the new file from $pod"
echo "PASS: Restricted admission enforced, $pod served a fresh emptyDir file with a read-only root"
echo "ASSERTION_DEPTH: L3"
