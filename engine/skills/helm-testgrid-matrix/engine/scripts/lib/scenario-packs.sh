#!/usr/bin/env bash
# A pack may supply every assertion. Never execute a partial scenario or
# report PASS before its pack references have been expanded.
require_resolved_packs() {
  local count
  count=$(yq '((.capabilities // []) | length) + ((.configurations // []) | length)' "$1") || return 1
  if [[ "$count" != 0 ]]; then
    echo "ERROR: unresolved scenario pack references in $1. Expand capabilities and configurations before execution." >&2
    return 1
  fi
}
