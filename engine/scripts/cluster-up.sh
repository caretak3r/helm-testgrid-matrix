#!/usr/bin/env bash
# Bring up a local cluster. kind by default; minikube or k3d if PROVIDER is set.
# Reuse an existing cluster unless a kind profile requires a fresh one.
# Does NOT mutate the user's global active kubeconfig context.
set -euo pipefail

# ---- Usage banner (checked before bash version preflight so --help always works) ----
usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Bring up a local Kubernetes cluster (kind by default; minikube or k3d if PROVIDER is set).
Reuses CLUSTER_NAME unless CTS_REQUIRE_FRESH=1 requests a new kind cluster.
Does NOT mutate the user's global active kubeconfig context.

Options:
  --help    Show this usage banner and exit

Environment:
  CLUSTER_NAME  Cluster name (must match ^helm-testgrid-matrix-[a-z0-9-]+\$; default: helm-testgrid-matrix-default)
  PROVIDER       Cluster provider: kind|minikube|k3d (default: kind)
  K8S_VERSION    Kubernetes version, e.g. v1.30.0
  KIND_CONFIG    Path to kind --config file
  CTS_REQUIRE_FRESH  Set to 1 to let kind reject an existing cluster name
  CTS_KIND_EXCLUSIVE_NETWORK  Set to 1 to give a new kind cluster its own Docker network named after it
                 (cluster-down.sh removes it; KIND_EXPERIMENTAL_DOCKER_NETWORK is set for kind)
EOF
  exit 0
}

case "${1:-}" in
  --help|-h) usage ;;
esac

# ---- Bash version preflight (VAL-ENGINE-039) ----
# Engine scripts use bash-4+ features (mapfile, associative arrays).
# On macOS default bash 3.2, fail preflight with a clear version error
# instead of the cryptic "mapfile: command not found".
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
  echo "ERROR: bash >= 4 required (running ${BASH_VERSION:-unknown})." >&2
  echo "       Install modern bash: brew install bash" >&2
  echo "       Then re-run with: /opt/homebrew/bin/bash $0 $*" >&2
  exit 1
fi

# Default cluster name satisfies ^helm-testgrid-matrix-[a-z0-9-]+$
CLUSTER_NAME="${CLUSTER_NAME:-helm-testgrid-matrix-default}"
PROVIDER="${PROVIDER:-kind}"
K8S_VERSION="${K8S_VERSION:-}"          # e.g. v1.30.0 — provider-specific node image is resolved below
KIND_CONFIG="${KIND_CONFIG:-}"          # optional path to a kind --config file (per-scenario)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# Source the shared prefix guard — exits 1 if CLUSTER_NAME doesn't match ^helm-testgrid-matrix-[a-z0-9-]+$
. "$SCRIPT_DIR/lib/prefix-check.sh"
. "$SCRIPT_DIR/lib/providers.sh"
. "$SCRIPT_DIR/lib/kind-network.sh"

# _read_k8s_version_from_config: read kubernetes.<provider> version from merged versions config.
# Reads engine/defaults/versions.yaml, optionally deep-merges with
# <PROJECT_DIR>/chart-test/versions.yaml (project values win on conflict).
# Usage: _read_k8s_version_from_config <provider>   (e.g. "kind" or "minikube")
# Outputs the raw version string from config, or empty if not found / yq unavailable.
_read_k8s_version_from_config() {
  local provider="$1"
  local engine_defaults="$ENGINE_DIR/defaults/versions.yaml"
  command -v yq >/dev/null 2>&1 || { echo ""; return; }
  [ -f "$engine_defaults" ] || { echo ""; return; }

  local project_versions="${PROJECT_DIR:-}/chart-test/versions.yaml"
  if [ -n "${PROJECT_DIR:-}" ] && [ -f "$project_versions" ]; then
    # shellcheck disable=SC2016  # single quotes intentional: $item is a yq variable, not shell
    yq eval-all '. as $item ireduce ({}; . * $item)' \
      "$engine_defaults" "$project_versions" 2>/dev/null \
      | yq ".kubernetes.\"$provider\" // \"\"" 2>/dev/null || echo ""
  else
    yq ".kubernetes.\"$provider\" // \"\"" "$engine_defaults" 2>/dev/null || echo ""
  fi
}

# If K8S_VERSION is not explicitly provided, read from versions.yaml config.
# Scenario-specified k8s_version takes precedence (run-scenario.sh exports K8S_VERSION
# from scenario YAML before invoking cluster-up.sh, so a non-empty K8S_VERSION here
# means the scenario or the caller already made an explicit choice).
if [ -z "$K8S_VERSION" ]; then
  _cfg_k8s_ver="$(_read_k8s_version_from_config "$PROVIDER")"
  if [ -n "$_cfg_k8s_ver" ] && [ "$_cfg_k8s_ver" != "null" ] && [ "$_cfg_k8s_ver" != "" ]; then
    K8S_VERSION="$_cfg_k8s_ver"
    echo "==> kubernetes version from config: $K8S_VERSION (provider=$PROVIDER)"
  fi
fi

# ---- Save the caller's current kubeconfig context so we can restore it ----
SAVED_CONTEXT=""
if command -v kubectl >/dev/null 2>&1; then
  SAVED_CONTEXT=$(kubectl config current-context 2>/dev/null || echo "")
fi

# CTS_NO_CONTEXT_RESTORE=1 defers context restore to the parent (e.g. run-scenario.sh).
# When set, cluster-up.sh does NOT restore the original context on exit so the
# scenario workflow (apply-scenario.sh, run-asserts.sh) runs against the cluster
# without a race window where the global context flips back to the caller's.
CTS_NO_CONTEXT_RESTORE="${CTS_NO_CONTEXT_RESTORE:-0}"

created_kind=0
owned_net=0
# On a failed fresh start, remove only a cluster this process created.
restore_context() {
  local rc=$?
  if [[ $rc != 0 && $created_kind == 1 && ${CTS_REQUIRE_FRESH:-0} == 1 ]]; then
    kind delete cluster --name "$CLUSTER_NAME" >&2 || echo "ERROR: teardown failed for $CLUSTER_NAME" >&2
  fi
  # An engine-made network goes with its cluster. With no cluster left it would leak.
  if [[ $rc != 0 && $owned_net == 1 ]] && ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
    kind_network_remove "$CLUSTER_NAME" >&2 || true
  fi
  if [ "$CTS_NO_CONTEXT_RESTORE" = "1" ]; then
    return 0
  fi
  if [ -n "${SAVED_CONTEXT:-}" ] && command -v kubectl >/dev/null 2>&1; then
    # Only restore if the current context isn't already what we want
    current=$(kubectl config current-context 2>/dev/null || echo "")
    if [ "$current" != "$SAVED_CONTEXT" ]; then
      kubectl config use-context "$SAVED_CONTEXT" >/dev/null 2>&1 || true
    fi
  fi
}
trap 'restore_context' EXIT

# ---- Cilium CNI fast-fail for non-kind providers ----
if [ "${CTS_CNI:-}" = "cilium" ] && [ "$PROVIDER" != "kind" ]; then
  echo "ERROR: Cilium-as-CNI is only supported on kind (provider='$PROVIDER' requested)." >&2
  echo "       Cilium must be installed during cluster bring-up, BEFORE the node-ready wait," >&2
  echo "       which is only implemented for kind in this engine." >&2
  exit 1
fi

# kind and k3d need a running Docker daemon; without this check kind prints a JSON dump instead of an instruction.
require_docker() {
  # No docker CLI: kind can use podman or nerdctl, k3d uses the Docker API socket.
  command -v docker >/dev/null 2>&1 || return 0
  docker info >/dev/null 2>&1 || { echo "ERROR: Docker is not running. Start Docker, then run the command again." >&2; exit 1; }
}

case "$(provider_lifecycle "$PROVIDER")" in
  authored-only)
    echo "==> Cloud-native provider '$PROVIDER' — authored only; skipping cluster operations." >&2
    echo "    This repo does not run cloud-native scenarios. Apply the scenario to your own" >&2
    echo "    $PROVIDER cluster following the primer instructions." >&2
    exit 0 ;;
  local) : ;;
  *)
    echo "ERROR: unknown PROVIDER='$PROVIDER' (supported: kind, minikube, k3d)" >&2
    exit 1 ;;
esac

case "$PROVIDER" in
  kind)
    command -v kind >/dev/null 2>&1 || { echo "ERROR: kind not installed (brew install kind)" >&2; exit 1; }
    # kind can also run on podman/nerdctl
    [ "${KIND_EXPERIMENTAL_PROVIDER:-docker}" = "docker" ] && require_docker

    # Never reuse a cluster with unknown addons for a profile. Let kind
    # enforce name uniqueness at creation, including concurrent starts.
    reuse_kind_cluster() {
      [ "${CTS_REQUIRE_FRESH:-0}" != 1 ] && kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"
    }

    # A cluster that needs its own Docker network gets it before kind creates the nodes.
    if [ "${CTS_KIND_EXCLUSIVE_NETWORK:-0}" = 1 ] && ! reuse_kind_cluster; then
      kind_network_ensure "$CLUSTER_NAME" || exit 1
      owned_net=$CTS_NET_OWNED
      export KIND_EXPERIMENTAL_DOCKER_NETWORK="$CLUSTER_NAME"
    fi

    # ---- Cilium CNI support ----
    if [ "${CTS_CNI:-}" = "cilium" ]; then
      if reuse_kind_cluster; then
        echo "==> kind cluster '$CLUSTER_NAME' already exists (CNI: Cilium) — re-verifying"
      else
        # With disableDefaultCNI:true in the kind config, nodes never become
        # Ready until a CNI is installed. Create WITHOUT --wait so kind does
        # not block indefinitely.
        echo "==> Creating kind cluster '$CLUSTER_NAME' (provider=$PROVIDER, CNI=cilium, no --wait)"
        args=(--name "$CLUSTER_NAME")
        [ -n "$KIND_CONFIG" ] && args+=(--config "$KIND_CONFIG")
        [ -n "$K8S_VERSION" ] && args+=(--image "kindest/node:${K8S_VERSION}")
        kind create cluster "${args[@]}"
        created_kind=1
      fi
      cilium_context="kind-${CLUSTER_NAME}"
      # Pinned to the kind context. This block runs only in the kind branch, so it never reaches a cloud cluster (VAL-CLOUDX-015).
      kubectl_ctx() { kubectl --context "$cilium_context" "$@"; }
      # install-cilium.sh owns the release pair. Source it in a subshell: CTS_CILIUM_PAIR_ONLY stops it
      # after the constants, so it installs nothing and its set -euo pipefail stays out of this shell.
      read -r cilium_ns cilium_rel < <(
        export CTS_CILIUM_PAIR_ONLY=1
        . "$SCRIPT_DIR/lib/install-cilium.sh" && echo "$CILIUM_NAMESPACE $CILIUM_RELEASE"
      ) || { echo "ERROR: cannot read the Cilium release pair from lib/install-cilium.sh" >&2; exit 1; }
      # Install Cilium if the daemonset is absent (fresh create OR half-created cluster)
      if ! kubectl_ctx -n "$cilium_ns" get ds "$cilium_rel" >/dev/null 2>&1; then
        # Manifests that Cilium reads once at start (Gateway API CRDs) must exist before it installs.
        # The API server answers before any CNI is up, so a CRD apply does not need Ready nodes.
        for _pre_manifest in ${CTS_CNI_PRE_MANIFESTS:-}; do
          echo "==> Applying CNI pre-manifest before Cilium: $_pre_manifest"
          # kubectl has no timeout on a URL fetch (--request-timeout does not cover it): fetch with curl, bounded.
          curl -fsSL --proto '=https' --max-time 120 "$_pre_manifest" |
            kubectl_ctx apply --server-side --force-conflicts -f -
        done
        # Resolve the control-plane IP on the kind docker network.
        # Cilium kube-proxy replacement needs the real API server host, not 127.0.0.1.
        _cp_ip=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "${CLUSTER_NAME}-control-plane" 2>/dev/null || echo "")
        if [ -z "$_cp_ip" ]; then
          echo "ERROR: unable to resolve control-plane IP for cluster '$CLUSTER_NAME' via docker inspect." >&2
          echo "       Is the cluster up? Try: docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' ${CLUSTER_NAME}-control-plane" >&2
          exit 1
        fi
        export K8S_SERVICE_HOST="$_cp_ip"
        echo "==> Resolved control-plane IP for Cilium: $K8S_SERVICE_HOST"

        # Install Cilium as the CNI (must happen BEFORE node-ready wait)
        CLUSTER_NAME="$CLUSTER_NAME" bash "$SCRIPT_DIR/lib/install-cilium.sh"
      fi
      kubectl config use-context "$cilium_context" >/dev/null

      # Wait for Cilium daemonset, then all nodes to become Ready
      echo "==> Waiting for Cilium daemonset rollout..."
      # ds/cilium stays literal: VAL-CILIUM-003 (cilium-cni.bats:473) greps this exact text.
      kubectl_ctx -n "$cilium_ns" rollout status ds/cilium --timeout=5m
      echo "==> Waiting for all nodes to become Ready..."
      kubectl_ctx wait --for=condition=Ready nodes --all --timeout=5m
      CONTEXT="kind-${CLUSTER_NAME}"
      # Set context for the duration of this script's execution
      kubectl config use-context "$CONTEXT" >/dev/null
      echo "==> Cluster nodes:"
      kubectl get nodes
      echo "==> OK: $CONTEXT ready (CNI: Cilium)"
      if [ "$CTS_NO_CONTEXT_RESTORE" = "1" ]; then
        echo "==> Note: kubeconfig context set to '$CONTEXT' (context restore deferred to caller)."
      else
        echo "==> Note: kubeconfig context was temporarily switched to '$CONTEXT' and will be restored on exit."
      fi
      exit 0
    fi
    # ---- End Cilium CNI support ----

    if reuse_kind_cluster; then
      echo "==> kind cluster '$CLUSTER_NAME' already exists"
    else
      echo "==> Creating kind cluster '$CLUSTER_NAME' (provider=$PROVIDER)"
      args=(--name "$CLUSTER_NAME" --wait 60s)
      [ -n "$KIND_CONFIG" ] && args+=(--config "$KIND_CONFIG")
      [ -n "$K8S_VERSION" ] && args+=(--image "kindest/node:${K8S_VERSION}")
      kind create cluster "${args[@]}"
      created_kind=1
    fi
    CONTEXT="kind-${CLUSTER_NAME}"
    ;;

  minikube)
    command -v minikube >/dev/null 2>&1 || { echo "ERROR: minikube not installed (brew install minikube)" >&2; exit 1; }

    # Check if profile already exists and is running
    existing_status=$(minikube status -p "$CLUSTER_NAME" -o json 2>/dev/null | jq -r '.Host // empty' 2>/dev/null || echo "")
    if [ "$existing_status" = "Running" ]; then
      echo "==> minikube profile '$CLUSTER_NAME' already running"
    else
      echo "==> Creating minikube profile '$CLUSTER_NAME' (provider=$PROVIDER)"
      mk_args=(-p "$CLUSTER_NAME" --wait=all --wait-timeout=180s)
      [ -n "$K8S_VERSION" ] && mk_args+=(--kubernetes-version="$K8S_VERSION")
      minikube start "${mk_args[@]}"
    fi
    CONTEXT="$CLUSTER_NAME"
    ;;

  k3d)
    command -v k3d >/dev/null 2>&1 || { echo "ERROR: k3d not installed (brew install k3d)" >&2; exit 1; }
    require_docker

    if k3d cluster list -o json 2>/dev/null | jq -e --arg n "$CLUSTER_NAME" '.[] | select(.name==$n)' >/dev/null; then
      echo "==> k3d cluster '$CLUSTER_NAME' already exists"
    else
      echo "==> Creating k3d cluster '$CLUSTER_NAME' (provider=$PROVIDER)"
      args=(cluster create "$CLUSTER_NAME" --wait)
      [ -n "$K8S_VERSION" ] && args+=(--image "rancher/k3s:${K8S_VERSION}-k3s1")
      k3d "${args[@]}"
    fi
    CONTEXT="k3d-${CLUSTER_NAME}"
    ;;
esac

# Set context for the duration of this script's execution (NOT the global default).
# Retry up to 5 times with a short sleep — kind occasionally writes the kubeconfig
# entry just before exiting, and a subsequent immediate use-context call can race
# the file-system flush on macOS APFS.  Retrying is safe and idempotent.
_ctx_switched=0
for _ctx_try in 1 2 3 4 5; do
  if kubectl config use-context "$CONTEXT" >/dev/null 2>&1; then
    _ctx_switched=1
    break
  fi
  echo "==> kubectl config use-context '$CONTEXT' failed (attempt $_ctx_try/5) — retrying in 1s..." >&2
  sleep 1
done
if [ "$_ctx_switched" -eq 0 ]; then
  echo "ERROR: unable to switch to kube context '$CONTEXT' after 5 attempts" >&2
  kubectl config get-contexts 2>&1 >&2 || true
  exit 1
fi
echo "==> Cluster nodes:"
kubectl get nodes
echo "==> OK: $CONTEXT ready"
if [ "$CTS_NO_CONTEXT_RESTORE" = "1" ]; then
  echo "==> Note: kubeconfig context set to '$CONTEXT' (context restore deferred to caller)."
else
  echo "==> Note: kubeconfig context was temporarily switched to '$CONTEXT' and will be restored on exit."
fi
