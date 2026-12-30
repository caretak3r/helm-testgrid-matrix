#!/usr/bin/env bash
# providers.sh — provider lifecycle predicates read from defaults/providers.yaml.
# Source this; it defines functions only and has no side effects at parse time.
#
# Usage:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   . "$SCRIPT_DIR/lib/providers.sh"
#
# The manifest is read with bash builtins only, not yq: cluster-up.sh and
# cluster-down.sh must work on a PATH with no yq (their tests run that way), and
# a provider name is only ever compared as a string, never parsed as a query.

_CTS_PROVIDERS_MANIFEST="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/defaults/providers.yaml"

# _provider_field <provider> <field> — prints the field value; fails if absent.
# shortcut: reads the manifest's fixed two-level layout (no comments after values), upgrade to yq if the layout grows.
_provider_field() {
  local want="$1" field="$2" line cur="" val
  [ -n "$want" ] || return 1
  [ -r "$_CTS_PROVIDERS_MANIFEST" ] || {
    echo "ERROR: provider manifest missing or unreadable: $_CTS_PROVIDERS_MANIFEST" >&2
    return 2
  }
  while IFS= read -r line; do
    case "$line" in
      "  "[!\ ]*:) cur="${line#  }"; cur="${cur%:}" ;;
      "    $field: "*)
        [ "$cur" = "$want" ] || continue
        val="${line#*: }"; val="${val#\"}"; val="${val%\"}"
        printf '%s\n' "$val"
        return 0 ;;
    esac
  done < "$_CTS_PROVIDERS_MANIFEST"
  return 1
}

# provider_lifecycle <provider> — prints local, authored-only, or unknown.
provider_lifecycle() {
  _provider_field "${1:-}" lifecycle || echo unknown
}

# provider_is_cloud <provider> — exit 0 only for an authored-only provider.
provider_is_cloud() {
  [ "$(provider_lifecycle "${1:-}")" = "authored-only" ]
}

# provider_context <provider> <cluster_name> — kube context for a local provider, else empty.
provider_context() {
  [ "$(provider_lifecycle "${1:-}")" = "local" ] || { echo ""; return 0; }
  echo "$(_provider_field "$1" context_prefix)${2:-}"
}
