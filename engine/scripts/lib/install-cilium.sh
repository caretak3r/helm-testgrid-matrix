#!/usr/bin/env bash
# Install Cilium as the cluster CNI in kube-proxy replacement mode.
# Invoked by cluster-up.sh when CTS_CNI=cilium (kind only).
#
# Expects: CTS_CNI_VERSION, CTS_CNI_KPR, CTS_CNI_VALUES, K8S_SERVICE_HOST, CLUSTER_NAME
#   CTS_CNI_VERSION  — explicit Cilium chart version (takes precedence)
#   CTS_CNI_KPR      — kube-proxy replacement flag (default: true)
#   CTS_CNI_VALUES   — optional path to Cilium helm values file
#   K8S_SERVICE_HOST — control-plane IP on the kind docker network
#   CLUSTER_NAME     — kind cluster name; helm is pinned to context kind-<CLUSTER_NAME>
#
# Version resolution: CTS_CNI_VERSION → merged versions.yaml cni.cilium.version → fallback 1.19.4
set -euo pipefail

# ---- Helm release of the CNI: the single source ----
# profile-addons.sh reads the namespace/release pair (cilium_release_pair), so the profile gate lint
# derives it from here. CTS_CILIUM_PAIR_ONLY=1 makes a sourcing shell stop after the constants.
# The DaemonSet name is a chart default, not the release name: cluster-up.sh waits on CILIUM_DAEMONSET.
CILIUM_NAMESPACE=kube-system
CILIUM_RELEASE=cilium
# shellcheck disable=SC2034  # read by cluster-up.sh, which sources this file
CILIUM_DAEMONSET=cilium
[ -z "${CTS_CILIUM_PAIR_ONLY:-}" ] || return 0

# ---- Resolve script/engine dirs ----
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

# ---- Fallback version (no-config case) ----
FALLBACK_CILIUM_VERSION="1.19.4"

# ---- _read_cni_version: read cni.cilium.version from merged versions config ----
# Mirrors _read_k8s_version_from_config in cluster-up.sh.
# Usage: _read_cni_version
# Outputs the raw version string from config, or empty if not found / yq unavailable.
_read_cni_version() {
  local engine_defaults="$ENGINE_DIR/defaults/versions.yaml"
  command -v yq >/dev/null 2>&1 || { echo ""; return; }
  [ -f "$engine_defaults" ] || { echo ""; return; }

  local project_versions="${PROJECT_DIR:-}/chart-test/versions.yaml"
  local merged=""

  if [ -n "${PROJECT_DIR:-}" ] && [ -f "$project_versions" ]; then
    # shellcheck disable=SC2016  # single quotes intentional: $item is a yq variable
    merged=$(yq eval-all '. as $item ireduce ({}; . * $item)' \
      "$engine_defaults" "$project_versions" 2>/dev/null)
  else
    merged=$(yq '.' "$engine_defaults" 2>/dev/null)
  fi

  if [ -n "$merged" ]; then
    echo "$merged" | yq '.cni.cilium.version // ""' 2>/dev/null || echo ""
  else
    echo ""
  fi
}

# ---- Resolve cilium version ----
CILIUM_VERSION="${CTS_CNI_VERSION:-}"
if [ -z "$CILIUM_VERSION" ] || [ "$CILIUM_VERSION" = "null" ]; then
  _cfg_cilium_ver="$(_read_cni_version)"
  if [ -n "$_cfg_cilium_ver" ] && [ "$_cfg_cilium_ver" != "null" ] && [ "$_cfg_cilium_ver" != "" ]; then
    CILIUM_VERSION="$_cfg_cilium_ver"
    echo "==> cilium version from config: $CILIUM_VERSION"
  else
    CILIUM_VERSION="$FALLBACK_CILIUM_VERSION"
    echo "==> cilium version from fallback: $CILIUM_VERSION"
  fi
fi

# ---- Resolve kube-proxy replacement flag ----
CILIUM_KPR="${CTS_CNI_KPR:-true}"

# ---- Private Helm repo state ----
# The chart comes from --repo, so the host repo list is never touched. A stale
# host entry would make Helm 4 fail with "no cached repo found".
helm_state=$(mktemp -d "${TMPDIR:-/tmp}/install-cilium.XXXXXXXX")
trap 'rm -rf -- "$helm_state"' EXIT
mkdir -p "$helm_state/cache"

# ---- Build and execute helm install/upgrade command ----
echo "==> Installing Cilium CNI (version=$CILIUM_VERSION, kubeProxyReplacement=$CILIUM_KPR)"
# K8S_SERVICE_HOST is expected to be set by the caller (cluster-up.sh)
# after resolving the control-plane IP via docker inspect.
SVC_HOST="${K8S_SERVICE_HOST:-}"
if [ -z "$SVC_HOST" ]; then
  echo "ERROR: K8S_SERVICE_HOST is not set — cannot install Cilium without the API server host IP." >&2
  echo "       cluster-up.sh must resolve the control-plane IP via docker inspect and export K8S_SERVICE_HOST." >&2
  exit 1
fi

# Never install into whatever context happens to be current.
if [ -z "${CLUSTER_NAME:-}" ]; then
  echo "ERROR: CLUSTER_NAME is not set — refusing to install Cilium into the current kube context." >&2
  echo "       cluster-up.sh must pass the kind cluster name so helm is pinned to kind-<CLUSTER_NAME>." >&2
  exit 1
fi

helm_args=(
  upgrade --install "$CILIUM_RELEASE" cilium --repo https://helm.cilium.io
  --kube-context "kind-${CLUSTER_NAME}"
  --version "$CILIUM_VERSION"
  --namespace "$CILIUM_NAMESPACE"
  --set "kubeProxyReplacement=$CILIUM_KPR"
  --set "k8sServiceHost=$SVC_HOST"
  --set k8sServicePort=6443
  --set operator.replicas=1
  --set ipam.mode=kubernetes
)

# Include optional values file
if [ -n "${CTS_CNI_VALUES:-}" ] && [ -f "$CTS_CNI_VALUES" ]; then
  echo "==> Using Cilium values file: $CTS_CNI_VALUES"
  helm_args+=(-f "$CTS_CNI_VALUES")
fi

# The actual helm command — stubbed in bats via PATH override
if ! HELM_REPOSITORY_CONFIG=$helm_state/repositories.yaml HELM_REPOSITORY_CACHE=$helm_state/cache \
  helm "${helm_args[@]}" 2>&1; then
  echo "ERROR: helm install/upgrade cilium failed" >&2
  exit 1
fi

echo "==> Cilium CNI installed successfully"
