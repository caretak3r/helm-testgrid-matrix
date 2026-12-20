#!/usr/bin/env bash
# DEPTH: L1
# Assert: annotations-present — every rendered/live object carries the configured
# extra annotations. Introspects helm template output and/or live kubectl get -o yaml.
# Returns {status: PASS|FAIL, detail} via exit code + stdout.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

SCENARIO="$1"; IDX="$2"

NS=$(yq ".asserts[$IDX].namespace" "$SCENARIO")
SOURCE=$(yq ".asserts[$IDX].source // \"both\"" "$SCENARIO")
ANNS_JSON=$(yq ".asserts[$IDX].annotations" -o json "$SCENARIO")
KINDS_JSON=$(yq ".asserts[$IDX].kinds // null" -o json "$SCENARIO")
RELEASE="${RELEASE:-$(yq '.product.release' "$SCENARIO")}"

if [ "$ANNS_JSON" = "null" ] || [ -z "$ANNS_JSON" ] || [ "$ANNS_JSON" = "{}" ]; then
  echo "FAIL: no annotations specified in assert config" >&2
  exit 1
fi

ann_keys()  { printf '%s' "$ANNS_JSON" | jq -r 'keys[]'; }
ann_value() { printf '%s' "$ANNS_JSON" | jq -r --arg k "$1" '.[$k]'; }

rendered_file=""
# shellcheck disable=SC2329  # invoked via trap
cleanup() { [ -n "$rendered_file" ] && [ -f "$rendered_file" ] && rm -f "$rendered_file"; return 0; }
trap cleanup EXIT

render_helm_template() {
  rendered_file="$(mktemp /tmp/cap-ann-rendered-XXXXXX)"
  mv "$rendered_file" "${rendered_file}.yaml"
  rendered_file="${rendered_file}.yaml"
  local chart release product_ns set_json
  chart=$(yq '.product.chart' "$SCENARIO")
  release=$(yq '.product.release' "$SCENARIO")
  product_ns=$(yq '.product.namespace' "$SCENARIO")
  set_json=$(yq '.product.set // {}' -o json "$SCENARIO")
  local helm_args=(template "$release" "$chart" -n "$product_ns")
  case "$chart" in oci://*) ;; /*) ;; *) chart="${PROJECT_DIR:-$PWD}/$chart"; helm_args=(template "$release" "$chart" -n "$product_ns") ;; esac
  while IFS= read -r vf; do
    helm_args+=(-f "$vf")
  done < <(product_values_files "$SCENARIO")
  if [ "$set_json" != "{}" ] && [ "$set_json" != "null" ]; then
    while IFS='=' read -r skey sval; do helm_args+=(--set "$skey=$sval"); done < <(printf '%s' "$set_json" | jq -r 'to_entries[] | "\(.key)=\(.value)"')
  fi
  helm "${helm_args[@]}" > "$rendered_file" 2>/dev/null || echo "" > "$rendered_file"
}

kind_matches_filter() {
  local kind="$1"
  if [ "$KINDS_JSON" = "null" ]; then return 0; fi
  # Exact kind match (not substring): check if kind is in the JSON array
  # using jq 'any(. == $k)' for exact string equality.
  local match; match=$(printf '%s' "$KINDS_JSON" | jq -r --arg k "$kind" 'any(.[]; . == $k)')
  [ "$match" = "true" ]
}

check_rendered_annotations() {
  local fail_count=0 matched=0 pod_checks=0 di indices
  local eviction_key=cluster-autoscaler.kubernetes.io/safe-to-evict
  local disruption_key=karpenter.sh/do-not-disrupt

  indices=$(rendered_doc_indices "$rendered_file") || return 1
  while IFS= read -r di; do
    local kind_val name_val
    kind_val=$(yq "select(di == $di) | .kind // \"\"" "$rendered_file" 2>/dev/null || echo "")
    name_val=$(yq "select(di == $di) | .metadata.name // \"\"" "$rendered_file" 2>/dev/null || echo "")

    if [ -z "$kind_val" ] || [ "$kind_val" = "null" ]; then
      continue
    fi

    if ! kind_matches_filter "$kind_val"; then
      continue
    fi
    matched=$((matched + 1))

    while IFS= read -r akey; do
      local expected_val found=0
      expected_val=$(ann_value "$akey")

      # A controller annotation does not propagate to the pods it creates.
      if [ "$akey" = "$eviction_key" ] || [ "$akey" = "$disruption_key" ]; then
        local pod_path
        pod_path=$(pod_template_path "$kind_val") || continue
        pod_checks=$((pod_checks + 1))
        if ! yq -o=json "select(di == $di) | $pod_path | .metadata.annotations" "$rendered_file" |
            jq -e --arg key "$akey" --arg value "$expected_val" '.[$key] == $value' >/dev/null; then
          echo "  $kind_val/$name_val: missing or incorrect pod annotation '$akey=$expected_val'" >&2
          fail_count=$((fail_count + 1))
        fi
        continue
      fi

      local meta_val
      meta_val=$(yq "select(di == $di) | .metadata.annotations[\"$akey\"] // \"\"" "$rendered_file" 2>/dev/null || echo "")
      [ "$meta_val" = "$expected_val" ] && found=1

      case "$kind_val" in
        Deployment|StatefulSet|DaemonSet|Job|ReplicaSet)
          local tpl_val
          tpl_val=$(yq "select(di == $di) | .spec.template.metadata.annotations[\"$akey\"] // \"__ABSENT__\"" "$rendered_file" 2>/dev/null || echo "__ABSENT__")
          [ "$tpl_val" = "$expected_val" ] && found=1
          ;;
      esac

      if [ "$found" -eq 0 ]; then
        echo "  missing annotation '$akey=$expected_val' on $kind_val/$name_val (metadata=$meta_val)" >&2
        fail_count=$((fail_count + 1))
      fi
    done < <(ann_keys)
  done <<< "$indices"

  if [ "$matched" -eq 0 ]; then
    echo "FAIL: no rendered object matched the kinds filter ($KINDS_JSON); nothing was checked" >&2
    return 1
  fi

  if [ "$pod_checks" -eq 0 ] && jq -e --arg ca "$eviction_key" --arg karpenter "$disruption_key" \
      'has($ca) or has($karpenter)' >/dev/null <<< "$ANNS_JSON"; then
    echo "FAIL: no rendered pods or pod templates matched for disruption annotations" >&2
    return 1
  fi

  if [ "$fail_count" -gt 0 ]; then
    echo "FAIL: $fail_count annotation check(s) failed across $matched rendered objects" >&2
    return 1
  fi
  if [ "$pod_checks" -gt 0 ]; then
    echo "PASS: rendered annotations match, including $pod_checks pod disruption checks"
  else
    echo "PASS: all $matched rendered objects carry expected annotations"
  fi
  return 0
}

check_live_annotations() {
  local fail_count=0 obj_count=0
  local query_kinds
  if [ "$KINDS_JSON" != "null" ]; then
    query_kinds=$(printf '%s' "$KINDS_JSON" | jq -r '.[]' | tr '\n' ',' | sed 's/,$//')
  else
    query_kinds="deployment,service,configmap,ingress,networkpolicy,serviceaccount,role,rolebinding"
  fi
  local live_yaml
  # KUBE_CONTEXT picks the kubectl and helm context inside release_objects. The cause of a
  # failure lands on stderr (the assert log), not in the parsed YAML.
  if ! live_yaml=$(release_objects "$NS" "$query_kinds" yaml); then
    echo "FAIL: live query failed: release_objects $query_kinds -n $NS (cause above)" >&2
    return 1
  fi
  obj_count=$(printf '%s' "$live_yaml" | yq '.items | length' 2>/dev/null || echo "0")
  if [ "$obj_count" -eq 0 ]; then
    echo "FAIL: no live objects found in ns/$NS for release '$RELEASE' (kinds: $query_kinds)" >&2
    return 1
  fi

  local i=0
  while [ "$i" -lt "$obj_count" ]; do
    local kind name
    kind=$(printf '%s' "$live_yaml" | yq ".items[$i].kind // \"\"" 2>/dev/null || echo "")
    name=$(printf '%s' "$live_yaml" | yq ".items[$i].metadata.name // \"\"" 2>/dev/null || echo "")

    if ! kind_matches_filter "$kind"; then
      i=$((i + 1)); continue
    fi

    while IFS= read -r akey; do
      local expected_val found=0
      expected_val=$(ann_value "$akey")
      local meta_val
      meta_val=$(printf '%s' "$live_yaml" | yq ".items[$i].metadata.annotations[\"$akey\"] // \"\"" 2>/dev/null || echo "")
      [ "$meta_val" = "$expected_val" ] && found=1
      case "$kind" in Deployment|StatefulSet|DaemonSet|Job|ReplicaSet)
        local tpl_val
        tpl_val=$(printf '%s' "$live_yaml" | yq ".items[$i].spec.template.metadata.annotations[\"$akey\"] // \"__ABSENT__\"" 2>/dev/null || echo "__ABSENT__")
        [ "$tpl_val" = "$expected_val" ] && found=1 ;; esac
      if [ "$found" -eq 0 ]; then
        echo "  missing annotation '$akey=$expected_val' on $kind/$name" >&2
        fail_count=$((fail_count + 1))
      fi
    done < <(ann_keys)
    i=$((i + 1))
  done
  if [ "$fail_count" -gt 0 ]; then
    echo "FAIL: $fail_count live annotation check(s) failed" >&2
    return 1
  fi
  echo "PASS: all $obj_count live objects carry expected annotations"
  return 0
}

overall=0
if [ "$SOURCE" = "rendered" ] || [ "$SOURCE" = "both" ]; then
  render_helm_template
  if [ ! -s "$rendered_file" ]; then
    echo "FAIL: helm template produced no output" >&2
    overall=1
  elif ! check_rendered_annotations; then
    overall=1
  fi
fi
if [ "$SOURCE" = "live" ] || [ "$SOURCE" = "both" ]; then
  if ! check_live_annotations; then overall=1; fi
fi
exit "$overall"
