#!/usr/bin/env bash
# Create one fresh kind cluster. Return the validated plan only after admission.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: profile-up.sh [--profile NAME] [--addons CSV]

Select a preset or modify vanilla with comma-separated +addon,-addon toggles.
CLUSTER_NAME defaults to helm-testgrid-matrix-default. Use a new name per run.
PROJECT_DIR selects optional project version overrides. Tear down after success.
On success stdout contains the JSON profile plan. On failure expect exit 2,
INFRA_ERROR on stderr and no plan. Do not run product scenarios on failure.
EOF
}

stage="profile selection"
work=""
created=0
finish() {
  local rc=$?
  if [[ -n $work ]]; then rm -rf -- "$work"; fi
  if (( rc != 0 )); then
    echo "INFRA_ERROR: $stage" >&2
    if (( created )); then
      kind delete cluster --name "$CLUSTER_NAME" >&2 || echo "ERROR: teardown failed for $CLUSTER_NAME" >&2
    fi
    exit 2
  fi
}
trap finish EXIT

profile=vanilla
addons=""
if (( $# == 0 )); then usage >&2; exit 2; fi
while (( $# )); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --profile|--addons)
      if [[ -z ${2:-} ]]; then usage >&2; exit 2; fi
      if [[ $1 == --profile ]]; then profile=$2; else addons=$2; fi
      shift 2 ;;
    *) usage >&2; exit 2 ;;
  esac
done
if (( BASH_VERSINFO[0] < 4 )); then echo "ERROR: bash >= 4 required" >&2; exit 2; fi

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CLUSTER_NAME="${CLUSTER_NAME:-helm-testgrid-matrix-default}"
. "$dir/lib/prefix-check.sh"
. "$dir/lib/profile-validate.sh"
. "$dir/../asserts/lib/assert-helpers.sh"
plan=$(cts_validate_profile "$profile" "$addons")
# Match the runner. Never inherit a caller's context for profile operations.
export KUBE_CONTEXT="kind-$CLUSTER_NAME"
export HELM_KUBECONTEXT="$KUBE_CONTEXT"
kubectl_ctx() { kubectl --context "$KUBE_CONTEXT" "$@"; }

stage="profile versions"
files=("$dir/../defaults/versions.yaml")
if [[ -n ${PROJECT_DIR:-} && -f $PROJECT_DIR/chart-test/versions.yaml ]]; then
  files+=("$PROJECT_DIR/chart-test/versions.yaml")
fi
# shellcheck disable=SC2016 # $item is a yq variable
versions=$(yq eval-all -o=json '. as $item ireduce ({}; . * $item)' "${files[@]}")
K8S_VERSION=$(jq -er '.kubernetes.kind | select(test("^v[0-9]+[.][0-9]+[.][0-9]+$"))' <<<"$versions")
CTS_CNI=$(jq -er '.cni' <<<"$plan")
mode=$(jq -r '.istio_mode // ""' <<<"$plan")
enabled=$(jq -r '.enabled_addons[]' <<<"$plan")
export K8S_VERSION CTS_CNI
unset KIND_CONFIG CTS_CNI_VERSION CTS_CNI_VALUES CTS_CNI_KPR CTS_CNI_PRE_MANIFESTS
work=$(mktemp -d "${TMPDIR:-/tmp}/profile-up.XXXXXXXX")
if [[ $CTS_CNI == cilium ]]; then
  # Retain the installer fallback only when there is no configured pin.
  stage="resolve cilium"
  CTS_CNI_VERSION=$(jq -er '
    def pin: select(test("^v?[0-9]+[.][0-9]+[.][0-9]+([-+][0-9A-Za-z.-]+)?$"));
    if (.cni.cilium | has("version")) then .cni.cilium.version | pin
    elif (.preinstalls | has("cilium")) then .preinstalls.cilium.version | pin
    else "" end' <<<"$versions")
  export CTS_CNI_VERSION
  export KIND_CONFIG="$work/kind.yaml"
  cat > "$KIND_CONFIG" <<'YAML'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
  kubeProxyMode: none
nodes:
  - role: control-plane
  - role: worker
YAML
fi

# Resolve the entire selection before starting kind. Do not let Helm pick latest.
releases=()
namespaces=(kube-system)
required_crds=()
webhooks=()
. "$dir/lib/profile-addons.sh"
while IFS= read -r addon; do
  [[ -n $addon ]] || continue
  stage="resolve $addon"
  queue_addon "$addon" "$mode"
done <<<"$enabled"

stage="kind startup ($CLUSTER_NAME)"
PROVIDER=kind CTS_REQUIRE_FRESH=1 CTS_NO_CONTEXT_RESTORE=0 bash "$dir/cluster-up.sh" >&2
created=1
stage="nodes Ready"
kubectl_ctx wait --for=condition=Ready nodes --all --timeout=5m >&2
for release in "${releases[@]}"; do
  stage="install $release"
  install_chart "$release" "$mode" "$KUBE_CONTEXT" "$work" >&2
done

# Include Pending and failed Pods. Completed Helm jobs cannot become Ready.
for ns in "${namespaces[@]}"; do
  stage="pods Ready in $ns"
  kubectl_ctx -n "$ns" wait --for=condition=Ready pods --field-selector='status.phase!=Succeeded' --timeout=5m >&2
done

stage="CRD discovery"
crds=$(kubectl_ctx get crd -o name | cut -d/ -f2)
for name in "${required_crds[@]}"; do
  stage="missing CRD $name"
  grep -Fxq "$name" <<<"$crds"
done
if [[ -n $crds ]]; then
  stage="CRDs Established"
  kubectl_ctx wait --for=condition=Established crd --all --timeout=5m >&2
fi

# Controller registration and endpoints can lag Pod readiness. Keep the
# probe's diagnostic on stderr while the shared backoff helper retries.
log_probe() { "$@" 2>&1; }
await_probe() { wait_with_backoff 4 60 -- log_probe "$@" >&2; }

check_webhooks() {
  local hooks ns
  stage="admission webhook discovery"
  hooks=$(kubectl_ctx --request-timeout=15s get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json) || return 1
  for ns in "${webhooks[@]}"; do
    stage="admission webhook in $ns"
    jq -e --arg ns "$ns" 'any(.items[].webhooks[]?; .clientConfig.service.namespace == $ns)' <<<"$hooks" >/dev/null || return 1
  done
}

# A server dry-run alone can pass before the webhook registers.
if (( ${#webhooks[@]} )); then
  await_probe check_webhooks
fi
stage="Pod admission"
await_probe kubectl_ctx --request-timeout=15s -n default run profile-probe --image=registry.k8s.io/pause:3.10 --restart=Never --dry-run=server
for ns in "${webhooks[@]}"; do
  stage="$ns admission"
  await_probe probe_webhook "$ns" "$dir/../policies"
done

printf '%s\n' "$plan"
