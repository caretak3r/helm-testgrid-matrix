#!/usr/bin/env bash
# Resolve local project inputs. Keep versionless and v1 configs on their old defaults.
# The sweep checks the complete v2 schema. Direct runs also check paths before use.

project_config() {
  local config="$1/helm-testgrid-matrix.yaml"
  if [ ! -f "$config" ]; then
    echo '{}'
    return
  fi
  yq -o=json '.' "$config" | jq -cse '
    def local_path:
      type == "string" and length > 0 and
      (test("^/|^[a-zA-Z][a-zA-Z0-9+.-]*:|(^|/)\\.\\.(/|$)|[[:cntrl:]]") | not);
    if length > 1 then error("expected one project document") else .[0] // {} end |
    if (has("schema_version") | not) or .schema_version == 1 then {scenarios_dir}
    elif .schema_version != 2 then error("unsupported project schema_version")
    elif (has("scenario_sources") and
      (.scenario_sources | type != "array" or any(.[]; local_path | not)))
      then error("invalid scenario_sources: expected a list of local paths")
    else
      reduce ("chart_dir", "scenarios_dir", "values_map") as $key (.;
        if has($key) and (.[$key] | local_path | not)
        then error("invalid project path: " + $key) else . end)
    end'
}

# Reject symlinks that lead outside a v2 project, including the map file itself.
project_path() {
  local root="$1" rel="$2" version="$3" base target
  if [ "$version" = 2 ] && [ -e "$root/$rel" ]; then
    base=$(realpath "$root") || return 1
    target=$(realpath "$root/$rel") || return 1
    if [[ "$target" != "$base" && "$target" != "$base/"* ]]; then
      echo "ERROR: project path escapes project directory: $rel" >&2
      return 1
    fi
    if [ "$target" = "$base" ]; then
      printf '%s\n' "$root"
      return
    fi
    rel="${target#"$base"/}"
  fi
  printf '%s/%s\n' "$root" "$rel"
}

project_values_map() {
  local root="$1" cfg="$2" rel
  rel=$(jq -r '.values_map // "chart-test/values-map.yaml"' <<< "$cfg")
  project_path "$root" "$rel" "$(jq -r '.schema_version // 1' <<< "$cfg")"
}

# Print one directory per line. Check all roots before starting a partial run.
project_scenario_dirs() {
  local root="$1" cfg="$2" rel dir version
  version=$(jq -r '.schema_version // 1' <<< "$cfg")
  while IFS= read -r rel; do
    dir=$(project_path "$root" "$rel" "$version") || return 1
    [ -d "$dir" ] || { echo "ERROR: scenarios dir missing: $dir" >&2; return 1; }
    printf '%s\n' "$dir"
  done < <(jq -r '(.scenarios_dir // "chart-test/scenarios"), .scenario_sources[]?' <<< "$cfg")
}
