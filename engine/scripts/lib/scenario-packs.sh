#!/usr/bin/env bash
# Print a validated preinstall plan only for scenarios that reference packs.
# Keep the v1 path independent of the Python environment.
scenario_pack_preinstalls() {
  local count root="$2" s
  # Without a project config, nested chart-test/scenarios/ layouts give PROJECT_DIR
  # the chart-test directory; packs live in its parent.
  s="$(cd "$(dirname "$1")" && pwd)"
  if [[ "$s" == */chart-test/scenarios/* && "$root" == "$(cd "$s/../.." && pwd)" ]]; then
    root="${s%/chart-test/scenarios/*}"
  fi
  # Inspect every entry, including YAML merges and repeated keys. Only [] is empty.
  count=$(yq 'to_entries | map(
    select(.key == "capabilities" or .key == "configurations" or .key == "<<")
    | .value | select(tag != "!!seq" or length > 0)
  ) | length' "$1") || return 1
  [[ "$count" != 0 ]] || return 0
  uv run --quiet --frozen --no-dev --project "$ENGINE_DIR/testgrid" \
    python -I -m helm_testgrid_matrix.commands.pack_spec "$root" "$1"
}

# A pack may supply every assertion. Never execute a partial scenario or
# report PASS before its pack references have been expanded.
require_resolved_packs() {
  local plan
  plan=$(scenario_pack_preinstalls "$1" "$2") || return 1
  if [[ -n "$plan" ]]; then
    echo "ERROR: unresolved scenario pack references in $1. Expand capabilities and configurations before execution." >&2
    return 1
  fi
}
