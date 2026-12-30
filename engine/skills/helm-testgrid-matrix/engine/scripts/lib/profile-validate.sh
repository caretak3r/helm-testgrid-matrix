#!/usr/bin/env bash
# Source this file or run it directly. Validate before creating a cluster.
# cts_validate_profile PROFILE [ADDONS_CSV] prints one JSON plan on success.
# A name or +name enables it. -name disables it. Apply changes left to right.
# Bare istio defaults to sidecar. To switch modes, use -sidecar,ambient.
# Removing istio also clears its mode. Replace a CNI in the same selection.
# Example: cts_validate_profile core -ingress-nginx,traefik,-kindnet,cilium

cts_validate_profile() (
  set -o pipefail
  if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "Usage: cts_validate_profile PROFILE [ADDONS_CSV]" >&2
    return 2
  fi
  local dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../profiles" && pwd)" || return 1

  # Pass user input as data. Profile names never form paths or expressions.
  yq -o=json '.' "$dir/presets.yaml" "$dir/addons.yaml" |
    jq -sce --arg profile "$1" --arg csv "${2:-}" '
      def selected($group): map(select(. as $name | $group | index($name)));
      def explicit($items): {enabled: $items, defaults: []};

      .[0] as $presets | .[1] as $matrix
      | ($matrix.addons + $matrix.cnis + $matrix.istio_modes) as $known
      | ($presets[$profile] // error("unknown profile: " + $profile)) as $base
      | if ($base | type) != "array" or ($base - $known) != [] then
          error("invalid preset: " + $profile)
        else . end
      # Keep the implicit mode separate until all explicit mode choices are known.
      | reduce ($csv | split(",")[]) as $op (explicit($base);
          ($op | sub("^[+-]"; "")) as $name
          | if ($known | index($name)) == null then error("unknown addon: " + $op)
            elif $op == "-istio" then explicit(.enabled - ["istio"] - $matrix.istio_modes)
            elif $op | startswith("-") then
              .enabled -= [$name] | .defaults -= [$name]
            elif .enabled | index($name) then .
            elif $name == "istio" and (.enabled | selected($matrix.istio_modes) == []) then
              .enabled += [$name] | .defaults = ["sidecar"]
            elif $matrix.istio_modes | index($name) then explicit(.enabled + [$name])
            else .enabled += [$name] end)
      | .enabled + .defaults
      | reduce $matrix.conflicts[] as $pair (.;
          if ($pair - .) == [] then error("profile conflict: " + ($pair | join(" + ")))
          else . end)
      | selected($matrix.cnis) as $cni
      | selected($matrix.istio_modes) as $modes
      | if ($cni | length) != 1 then error("select exactly one CNI")
        elif $modes != [] and (index("istio") == null) then
          error($modes[0] + " requires istio")
        elif index("istio") and $modes == [] then
          error("istio requires a mode: sidecar or ambient")
        else {
          cluster_profile: $profile,
          cni: $cni[0],
          istio_mode: $modes[0],
          enabled_addons: selected($matrix.addons)
        } end
    '
)

# cts_profile_k8s_version [PROJECT_DIR] prints the kind node version a profile
# cluster uses: engine defaults, overridden by PROJECT_DIR/chart-test/versions.yaml.
cts_profile_k8s_version() (
  set -o pipefail
  local defaults files
  defaults="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../defaults" && pwd)/versions.yaml" || return 1
  files=("$defaults")
  if [[ -n ${1:-} && -f $1/chart-test/versions.yaml ]]; then
    files+=("$1/chart-test/versions.yaml")
  fi
  # shellcheck disable=SC2016 # $item is a yq variable
  yq eval-all -o=json '. as $item ireduce ({}; . * $item)' "${files[@]}" |
    jq -er '.kubernetes.kind | select(test("^v[0-9]+[.][0-9]+[.][0-9]+$"))'
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cts_validate_profile "$@"
fi
