#!/usr/bin/env bash
# DEPTH: L1
# Assert: probes-present — validates presence or absence of readiness, liveness,
# and startup probes on workload containers.
# When expect_present=true, asserts that every in-scope workload container
# carries the configured probe types.
# When expect_present=false, asserts that no probe blocks are present.
# Introspects helm template output and/or live kubectl get -o yaml.
# L2: When source=live, also verifies that release pods reach Ready state.
# Returns {status: PASS|FAIL, detail} via exit code + stdout.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

SCENARIO="$1"; IDX="$2"

NS=$(yq ".asserts[$IDX].namespace" "$SCENARIO")
SOURCE=$(yq ".asserts[$IDX].source // \"both\"" "$SCENARIO")
EXPECT_PRESENT=$(yq ".asserts[$IDX].expect_present" "$SCENARIO")
RELEASE="${RELEASE:-$(yq '.product.release' "$SCENARIO")}"

if [ "$EXPECT_PRESENT" != "true" ] && [ "$EXPECT_PRESENT" != "false" ]; then
  echo "FAIL: expect_present must be 'true' or 'false', got '$EXPECT_PRESENT'" >&2
  exit 1
fi

# Probe type flags (default: check readiness+liveness, not startup)
# NOTE: yq's // fallback treats boolean false as falsy and replaces it,
# so we must read the raw value and handle null/missing explicitly.
_raw=$(yq ".asserts[$IDX].check_readiness" "$SCENARIO")
CHECK_READINESS=$([ "$_raw" = "null" ] || [ -z "$_raw" ] && echo "true" || echo "$_raw")
_raw=$(yq ".asserts[$IDX].check_liveness" "$SCENARIO")
CHECK_LIVENESS=$([ "$_raw" = "null" ] || [ -z "$_raw" ] && echo "true" || echo "$_raw")
_raw=$(yq ".asserts[$IDX].check_startup" "$SCENARIO")
CHECK_STARTUP=$([ "$_raw" = "null" ] || [ -z "$_raw" ] && echo "false" || echo "$_raw")

kubectl_args=()
if [ -n "${KUBE_CONTEXT:-}" ]; then
  kubectl_args+=(--context "$KUBE_CONTEXT")
fi

rendered_file=""
# shellcheck disable=SC2329
cleanup() { [ -n "$rendered_file" ] && [ -f "$rendered_file" ] && rm -f "$rendered_file"; return 0; }
trap cleanup EXIT

render_helm_template() {
  rendered_file="$(mktemp /tmp/cap-probes-rendered-XXXXXX)"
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

check_rendered_probes() {
  local doc_count=0 fail_count=0 workload_count=0
  doc_count=$(count_rendered_docs "$rendered_file")
  if [ "$doc_count" -eq 0 ]; then
    echo "FAIL: no documents found in rendered output" >&2
    return 1
  fi

  local di=0
  while [ "$di" -lt "$doc_count" ]; do
    local kind_val name_val
    kind_val=$(yq "select(di == $di) | .kind // \"\"" "$rendered_file" 2>/dev/null || echo "")
    name_val=$(yq "select(di == $di) | .metadata.name // \"\"" "$rendered_file" 2>/dev/null || echo "")

    if [ -z "$kind_val" ] || [ "$kind_val" = "null" ]; then
      di=$((di + 1)); continue
    fi

    # Only check workload kinds
    case "$kind_val" in
      Deployment|StatefulSet|DaemonSet|Job|ReplicaSet)
        workload_count=$((workload_count + 1))
        ;;
      *)
        di=$((di + 1)); continue
        ;;
    esac

    local ctr_count
    ctr_count=$(yq "select(di == $di) | .spec.template.spec.containers | length" "$rendered_file" 2>/dev/null || echo "0")
    local ci=0
    while [ "$ci" -lt "$ctr_count" ]; do
      local ctr_name
      ctr_name=$(yq "select(di == $di) | .spec.template.spec.containers[$ci].name // \"container-$ci\"" "$rendered_file" 2>/dev/null || echo "container-$ci")

      if [ "$EXPECT_PRESENT" = "true" ]; then
        if [ "$CHECK_READINESS" = "true" ]; then
          local rprobe
          rprobe=$(yq "select(di == $di) | .spec.template.spec.containers[$ci].readinessProbe // null" "$rendered_file" 2>/dev/null || echo "null")
          if [ "$rprobe" = "null" ] || [ -z "$rprobe" ]; then
            echo "  $kind_val/$name_val container/$ctr_name: missing readinessProbe" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
        if [ "$CHECK_LIVENESS" = "true" ]; then
          local lprobe
          lprobe=$(yq "select(di == $di) | .spec.template.spec.containers[$ci].livenessProbe // null" "$rendered_file" 2>/dev/null || echo "null")
          if [ "$lprobe" = "null" ] || [ -z "$lprobe" ]; then
            echo "  $kind_val/$name_val container/$ctr_name: missing livenessProbe" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
        if [ "$CHECK_STARTUP" = "true" ]; then
          local sprobe
          sprobe=$(yq "select(di == $di) | .spec.template.spec.containers[$ci].startupProbe // null" "$rendered_file" 2>/dev/null || echo "null")
          if [ "$sprobe" = "null" ] || [ -z "$sprobe" ]; then
            echo "  $kind_val/$name_val container/$ctr_name: missing startupProbe" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
      else
        # expect_present=false: no probe blocks should be present
        if [ "$CHECK_READINESS" = "true" ]; then
          local rprobe
          rprobe=$(yq "select(di == $di) | .spec.template.spec.containers[$ci].readinessProbe // null" "$rendered_file" 2>/dev/null || echo "null")
          if [ "$rprobe" != "null" ] && [ -n "$rprobe" ]; then
            echo "  $kind_val/$name_val container/$ctr_name: unexpected readinessProbe present" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
        if [ "$CHECK_LIVENESS" = "true" ]; then
          local lprobe
          lprobe=$(yq "select(di == $di) | .spec.template.spec.containers[$ci].livenessProbe // null" "$rendered_file" 2>/dev/null || echo "null")
          if [ "$lprobe" != "null" ] && [ -n "$lprobe" ]; then
            echo "  $kind_val/$name_val container/$ctr_name: unexpected livenessProbe present" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
        if [ "$CHECK_STARTUP" = "true" ]; then
          local sprobe
          sprobe=$(yq "select(di == $di) | .spec.template.spec.containers[$ci].startupProbe // null" "$rendered_file" 2>/dev/null || echo "null")
          if [ "$sprobe" != "null" ] && [ -n "$sprobe" ]; then
            echo "  $kind_val/$name_val container/$ctr_name: unexpected startupProbe present" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
      fi
      ci=$((ci + 1))
    done
    di=$((di + 1))
  done

  if [ "$workload_count" -eq 0 ]; then
    echo "FAIL: no workload objects found in rendered output" >&2
    return 1
  fi

  if [ "$fail_count" -gt 0 ]; then
    echo "FAIL: $fail_count probe check(s) failed across $workload_count workload(s)" >&2
    return 1
  fi

  if [ "$EXPECT_PRESENT" = "true" ]; then
    echo "PASS: probes present on $workload_count workload(s)"
  else
    echo "PASS: no probes present on $workload_count workload(s)"
  fi
  return 0
}

show_release_pods() {
  local pns s
  while IFS=$'\t' read -r pns s; do kubectl "${kubectl_args[@]}" -n "$pns" get pods -l "$s" 2>/dev/null || true; done <<< "$1"
}

check_live_probes() {
  local fail_count=0 workload_count=0

  # Step 1 (L1): Check probe field presence on live workload specs (Deployment, StatefulSet, DaemonSet)
  # — release-scoped. KUBE_CONTEXT picks the kubectl and helm context inside release_objects.
  local dep_yaml
  if ! dep_yaml=$(release_objects "$NS" "deployment,statefulset,daemonset" yaml); then
    echo "FAIL: live query failed: release_objects deployment,statefulset,daemonset -n $NS (cause above)" >&2
    return 1
  fi
  local dep_count; dep_count=$(printf '%s' "$dep_yaml" | yq '.items | length' 2>/dev/null || echo "0")

  local i=0
  while [ "$i" -lt "$dep_count" ]; do
    local dname
    dname=$(printf '%s' "$dep_yaml" | yq ".items[$i].metadata.name // \"\"" 2>/dev/null || echo "")
    local wkind
    wkind=$(printf '%s' "$dep_yaml" | yq ".items[$i].kind // \"Deployment\"" 2>/dev/null || echo "Deployment")
    echo "  checking $wkind/$dname"
    workload_count=$((workload_count + 1))

    local ctr_count; ctr_count=$(printf '%s' "$dep_yaml" | yq ".items[$i].spec.template.spec.containers | length" 2>/dev/null || echo "0")
    local ci=0
    while [ "$ci" -lt "$ctr_count" ]; do
      local ctr_name; ctr_name=$(printf '%s' "$dep_yaml" | yq ".items[$i].spec.template.spec.containers[$ci].name // \"container-$ci\"" 2>/dev/null || echo "container-$ci")

      if [ "$EXPECT_PRESENT" = "true" ]; then
        if [ "$CHECK_READINESS" = "true" ]; then
          local rprobe
          rprobe=$(printf '%s' "$dep_yaml" | yq ".items[$i].spec.template.spec.containers[$ci].readinessProbe // null" 2>/dev/null || echo "null")
          if [ "$rprobe" = "null" ] || [ -z "$rprobe" ]; then
            echo "  $wkind/$dname container/$ctr_name: missing readinessProbe" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
        if [ "$CHECK_LIVENESS" = "true" ]; then
          local lprobe
          lprobe=$(printf '%s' "$dep_yaml" | yq ".items[$i].spec.template.spec.containers[$ci].livenessProbe // null" 2>/dev/null || echo "null")
          if [ "$lprobe" = "null" ] || [ -z "$lprobe" ]; then
            echo "  $wkind/$dname container/$ctr_name: missing livenessProbe" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
        if [ "$CHECK_STARTUP" = "true" ]; then
          local sprobe
          sprobe=$(printf '%s' "$dep_yaml" | yq ".items[$i].spec.template.spec.containers[$ci].startupProbe // null" 2>/dev/null || echo "null")
          if [ "$sprobe" = "null" ] || [ -z "$sprobe" ]; then
            echo "  $wkind/$dname container/$ctr_name: missing startupProbe" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
      else
        # expect_present=false
        if [ "$CHECK_READINESS" = "true" ]; then
          local rprobe
          rprobe=$(printf '%s' "$dep_yaml" | yq ".items[$i].spec.template.spec.containers[$ci].readinessProbe // null" 2>/dev/null || echo "null")
          if [ "$rprobe" != "null" ] && [ -n "$rprobe" ]; then
            echo "  $wkind/$dname container/$ctr_name: unexpected readinessProbe present" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
        if [ "$CHECK_LIVENESS" = "true" ]; then
          local lprobe
          lprobe=$(printf '%s' "$dep_yaml" | yq ".items[$i].spec.template.spec.containers[$ci].livenessProbe // null" 2>/dev/null || echo "null")
          if [ "$lprobe" != "null" ] && [ -n "$lprobe" ]; then
            echo "  $wkind/$dname container/$ctr_name: unexpected livenessProbe present" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
        if [ "$CHECK_STARTUP" = "true" ]; then
          local sprobe
          sprobe=$(printf '%s' "$dep_yaml" | yq ".items[$i].spec.template.spec.containers[$ci].startupProbe // null" 2>/dev/null || echo "null")
          if [ "$sprobe" != "null" ] && [ -n "$sprobe" ]; then
            echo "  $wkind/$dname container/$ctr_name: unexpected startupProbe present" >&2
            fail_count=$((fail_count + 1))
          fi
        fi
      fi
      ci=$((ci + 1))
    done
    i=$((i + 1))
  done

  if [ "$workload_count" -eq 0 ]; then
    echo "FAIL: no live workload objects found" >&2
    return 1
  fi

  if [ "$fail_count" -gt 0 ]; then
    echo "FAIL: $fail_count live probe field check(s) failed across $workload_count workload(s)" >&2
    return 1
  fi

  # Step 2 (L2): Verify release pods actually reach Ready=True.
  # This proves the readinessProbe transitions to passing, not just that
  # the probe field exists in the pod template.
  echo "Verifying pods are Ready via readiness probe transition..."
  local pod_sels pod_count rc=0
  pod_sels=$(release_pod_selectors "$NS") || rc=$?
  if [ "$rc" -eq 2 ]; then
    echo "ASSERTION_RESULT: FAIL"
    return 1
  elif [ "$rc" -ne 0 ]; then
    echo "FAIL: no release pods found in ns/$NS" >&2
    return 1
  fi
  pod_count=$(while IFS=$'\t' read -r pns s; do kubectl "${kubectl_args[@]}" get pods -n "$pns" -l "$s" -o name 2>/dev/null; done <<< "$pod_sels" | wc -l | tr -d ' ')
  echo "  Found $pod_count release-scoped pod(s), polling for Ready=True..."

  # Poll for all pods Ready=True using wait_with_backoff
  local retries=30
  local timeout_sec=300

  export CTS_PROBE_SELECTOR="$pod_sels"
  if wait_with_backoff "$retries" "$timeout_sec" -- bash "$SCRIPT_DIR/lib/probe-pods-ready.sh"; then
    echo "PASS: release pods Ready in ns/$NS — readiness probe transition verified"
    show_release_pods "$pod_sels"
  else
    echo "FAIL: release pods did not reach Ready=True within timeout" >&2
    show_release_pods "$pod_sels"
    return 1
  fi

  return 0
}

overall=0
if [ "$SOURCE" = "rendered" ] || [ "$SOURCE" = "both" ]; then
  render_helm_template
  if [ ! -s "$rendered_file" ]; then
    echo "FAIL: helm template produced no output" >&2
    overall=1
  elif ! check_rendered_probes; then
    overall=1
  fi
fi
if [ "$SOURCE" = "live" ] || [ "$SOURCE" = "both" ]; then
  if ! check_live_probes; then overall=1; fi
fi
exit "$overall"
