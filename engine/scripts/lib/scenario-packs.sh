#!/usr/bin/env bash
# Print a validated execution plan only for scenarios that reference packs.
# Keep the v1 path independent of the Python environment.
scenario_pack_plan() {
  local count output root="$2" s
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
  output=$(uv run --quiet --frozen --no-dev --project "$ENGINE_DIR/testgrid" \
    python -I -m helm_testgrid_matrix.commands.pack_spec "$root" "$1") || return 1
  [[ "$output" != null ]] || return 0
  # Never fall back to asserts: [] if the loader returned no usable plan.
  if ! jq -se 'length == 1 and (.[0] |
      (.assertion_packs | type == "array" and length > 0) and
      (.scenario.asserts | length) >= (.assertion_packs | length))' <<< "$output" >/dev/null; then
    echo "ERROR: incomplete scenario pack plan for $1" >&2
    return 1
  fi
  printf '%s\n' "$output"
}

# Preserve distinct files when multiple packs use e.g. fixtures/values.yaml.
preinstall_fixture_name() {
  if [[ -n "$EXPANDED_SCENARIO" ]]; then
    printf 'preinstall-%s/' "$1"
  fi
  basename "$2"
}

bundle_pack_assertions() {
  local i field path dest
  local -a fields
  for i in "${!ASSERTION_PACKS[@]}"; do
    case "$(yq ".asserts[$i].type" "$SCENARIO")" in
      smoke-script) fields=(path) ;;
      policy-denies-violation) fields=(violating_fixture compliant_fixture) ;;
      *) continue ;;
    esac
    for field in "${fields[@]}"; do
      path=$(yq ".asserts[$i].$field" "$SCENARIO")
      dest="./fixtures/assert-$i/$field"
      mkdir -p "$ARTIFACTS_DIR/${dest%/*}"
      cp -f "$PROJECT_DIR/$path" "$ARTIFACTS_DIR/$dest"
      DEST="$dest" yq -i ".asserts[$i].$field = strenv(DEST)" "$ARTIFACTS_DIR/scenario.yaml"
    done
  done
}
