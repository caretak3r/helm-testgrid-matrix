#!/usr/bin/env bash
# Print a validated execution plan only for scenarios that reference packs.
# Keep the v1 path independent of the Python environment.
scenario_pack_plan() {
  local count output root="$2" base="$2" s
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
    python -I -m helm_testgrid_matrix.commands.pack_spec "$root" "$1" "$base") || return 1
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

# Fields of assertion $2 in scenario $1 that name files under PROJECT_DIR.
assertion_file_fields() {
  case "$(yq ".asserts[$2].type" "$1")" in
    smoke-script) echo path ;;
    policy-denies-violation) echo violating_fixture compliant_fixture ;;
  esac
}

# Stop when a pack assertion file is missing: the assertion would never run.
require_pack_assertion_files() {
  local i field path
  for ((i = 0; i < $2; i++)); do
    for field in $(assertion_file_fields "$1" "$i"); do
      path=$(yq ".asserts[$i].$field" "$1")
      [[ -f "$PROJECT_DIR/$path" ]] || {
        echo "ERROR: asserts[$i].$field not found: $PROJECT_DIR/$path" >&2
        exit 1
      }
    done
  done
}

bundle_pack_assertions() {
  local i field path dest
  for i in "${!ASSERTION_PACKS[@]}"; do
    for field in $(assertion_file_fields "$SCENARIO" "$i"); do
      path=$(yq ".asserts[$i].$field" "$SCENARIO")
      dest="./fixtures/assert-$i/$field"
      mkdir -p "$ARTIFACTS_DIR/${dest%/*}"
      cp -f "$PROJECT_DIR/$path" "$ARTIFACTS_DIR/$dest"
      DEST="$dest" yq -i ".asserts[$i].$field = strenv(DEST)" "$ARTIFACTS_DIR/scenario.yaml"
    done
  done
}
