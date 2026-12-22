#!/usr/bin/env bash
# Resolve a complete request before installing any prerequisite. Keep all
# unknown-intent failures ahead of SKIPs. The caller owns result reporting.
load_product_intents() {
  local id="$1" requested="$2" map_file cfg resolved name pairs pair
  _INTENT_SET_ARGS=()
  INTENT_GAPS='[]'
  INTENT_OVERRIDES='{}'
  [[ "$requested" != '{}' ]] || return 0
  . "$SCRIPT_DIR/lib/project-config.sh"
  cfg=$(project_config "$PROJECT_DIR")
  map_file=$(project_values_map "$PROJECT_DIR" "$cfg")
  if [ ! -f "$map_file" ]; then
    echo "ERROR: scenario '$id' uses product.intents but $map_file does not exist" >&2
    echo "       No cluster will be created." >&2
    return 1
  fi

  # Resolve the whole request before deciding to skip. A declared gap must
  # never conceal a different intent that the chart author has not reviewed.
  if ! resolved=$(yq -o=json '.' "$map_file" | jq -sce --argjson requested "$requested" '
    (if length != 1 or .[0].schema_version != 1 or (.[0].intents | type) != "object"
     then error("expected one v1 values map") else .[0] end) as $map |
    $requested | to_entries | map(
      .key as $name |
      if ($map.intents | has($name)) then
        $map.intents[$name] as $entry |
        (if .value == true and ($entry | has("value")) then $entry.value else .value end) as $value |
        if ($entry.path | type) != "string" or ($entry.path | test("^$|[\r\n\u0000]"))
        then error("invalid path for " + $name)
        elif ($value | type | IN("boolean", "number", "string") | not)
        then error("invalid value for " + $name)
        else {key: $entry.path, value: $value} end
      else
        (first($map.unsupported[]? | select(.intent == $name) | .reason) // null) as $reason |
        if ($reason | type) == "string" and $reason != ""
        then {intent: $name, reason: $reason} else {missing: $name} end
      end
    )'); then
    echo "ERROR: cannot resolve intents using $map_file. No cluster will be created." >&2
    return 1
  fi

  if name=$(jq -er 'first(.[] | select(has("missing")) | .missing)' <<< "$resolved"); then
    echo "ERROR: intent '$name' not present in values-map (never guess silently); add it to intents: or unsupported:" >&2
    echo "       No cluster will be created." >&2
    return 1
  fi
  INTENT_GAPS=$(jq -c 'map(select(has("intent")))' <<< "$resolved")
  [[ "$INTENT_GAPS" == '[]' ]] || return 0
  # shellcheck disable=SC2034  # The runner stores these paths in the replay bundle.
  INTENT_OVERRIDES=$(jq -c 'from_entries' <<< "$resolved")
  pairs=$(jq -r '.[] | .key + "=" + (.value | tojson)' <<< "$resolved")
  while IFS= read -r pair; do
    _INTENT_SET_ARGS+=(--set-json "$pair")
  done <<< "$pairs"
}
