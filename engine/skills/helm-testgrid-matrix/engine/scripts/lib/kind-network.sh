#!/usr/bin/env bash
# Exclusive Docker bridge for one kind cluster (MetalLB layer 2 needs one).
# Sourced by cluster-up.sh and cluster-down.sh; no side effects on load.
#
# The bridge is named after the cluster and carries two labels:
#   helm-testgrid-matrix.owner=<cluster>      checked by assertions/metallb-loadbalancer.sh
#   helm-testgrid-matrix.created-by=engine    this engine made it, so this engine may remove it
# A bridge without the second label belongs to the caller and is never removed here.

CTS_NET_OWNER_LABEL="helm-testgrid-matrix.owner"
CTS_NET_ENGINE_LABEL="helm-testgrid-matrix.created-by"

# Prints "<owner>/<created-by>" for network $1. Fails when the network is absent.
_kind_network_labels() {
  docker network inspect \
    --format "{{index .Labels \"$CTS_NET_OWNER_LABEL\"}}/{{index .Labels \"$CTS_NET_ENGINE_LABEL\"}}" \
    "$1" 2>/dev/null
}

# kind_network_ensure NAME
# Creates the bridge unless it exists. Sets CTS_NET_OWNED=1 when this engine
# made it (now or in an earlier run), 0 when the caller made it.
# Fails on a same-named network that has no matching owner label.
kind_network_ensure() {
  local name="$1" labels subnet
  CTS_NET_OWNED=0
  if labels=$(_kind_network_labels "$name"); then
    case "$labels" in
      "$name/engine") CTS_NET_OWNED=1 ;;
      "$name/") ;;
      *)
        echo "ERROR: Docker network '$name' exists but is not owned by cluster '$name'. Refusing to use it." >&2
        return 1
        ;;
    esac
    return 0
  fi
  echo "==> Creating exclusive Docker network '$name'"
  docker network create --label "$CTS_NET_OWNER_LABEL=$name" --label "$CTS_NET_ENGINE_LABEL=engine" "$name" >/dev/null \
    || { echo "ERROR: could not create Docker network '$name'" >&2; return 1; }
  # shellcheck disable=SC2034  # read by cluster-up.sh, which sources this file
  CTS_NET_OWNED=1
  # The MetalLB probe reads /16 and /24 only. Docker can hand out a /20 once its 172.x pool is used up.
  subnet=$(docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$name" 2>/dev/null || true)
  if [[ ! $subnet =~ ^[0-9.]+/(16|24)\ $ ]]; then
    echo "ERROR: Docker gave network '$name' the subnet '${subnet% }'; the MetalLB probe needs one IPv4 /16 or /24." >&2
    kind_network_remove "$name" || true
    return 1
  fi
}

# kind_network_remove NAME
# Removes the bridge only when it is owned by cluster NAME and was made by this
# engine. Anything else (absent, foreign, made by the caller) is left alone.
kind_network_remove() {
  local name="$1"
  command -v docker >/dev/null 2>&1 || return 0
  [ "$(_kind_network_labels "$name" || true)" = "$name/engine" ] || return 0
  echo "==> Removing exclusive Docker network '$name'"
  docker network rm "$name" >/dev/null \
    || { echo "ERROR: could not remove Docker network '$name'" >&2; return 1; }
}
