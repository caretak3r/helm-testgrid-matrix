#!/usr/bin/env bash
# Sourced only by run-scenario.sh on a ready profile. Dispatch owns the
# cluster. This process owns exactly the namespace it successfully creates.

profile_namespace_error() {
  local msg="INFRA_ERROR: $1 failed for $PRODUCT_NS"
  echo "$msg" >&2
  result_mark_failed "$RESULT" "$1" "$msg" || true
  exit 2
}

profile_delete_namespace() {
  kubectl_ctx delete namespace "$PRODUCT_NS" --wait=true --timeout=2m \
    || profile_namespace_error namespace-cleanup
}

profile_create_namespace() {
  # Do not adopt or later delete a namespace if it already exists.
  kubectl_ctx create namespace "$PRODUCT_NS" || profile_namespace_error namespace-create
  trap 'trap "" INT TERM; restore_original_context; profile_delete_namespace' EXIT
}

profile_preinstalls() {
  local i count item ns release path fixture
  count=$(yq '.cluster.preinstall // [] | length' "$SCENARIO")
  # Remove shared releases from the execution copy only. Keep them in the
  # replay bundle so a standalone replay can still install its dependencies.
  for ((i=count-1; i>=0; i--)); do
    item=".cluster.preinstall[$i]"
    ns=$(yq "$item.namespace // \"\"" "$SCENARIO")
    case "$(yq "$item.kind // \"helm\"" "$SCENARIO")" in
      helm)
        [[ $ns != "$PRODUCT_NS" ]] || continue
        release=$(yq "$item.release" "$SCENARIO")
        helm_ctx status "$release" --namespace "$ns" -o json | jq -e '.info.status == "deployed"' >/dev/null \
          || fail preinstall "Profile requires a deployed release $ns/$release. Select the addon or run without a profile."
        echo "==> Reuse profile release $ns/$release"
        yq -i "del($item)" "$SCENARIO"
        ;;
      raw_manifest)
        [[ $ns == "$PRODUCT_NS" ]] || fail preinstall "Profile fixtures must target the product namespace. Use an isolated run for shared resources."
        path=$(yq "$item.path" "$SCENARIO")
        case "$path" in http://*|https://*) continue ;; esac
        # kubectl --namespace rejects a conflicting metadata.namespace, and a
        # cluster-local host (<name>.<ns>.svc, e.g. a certificate SAN) must name
        # the profile namespace. Change the vendored fixture, never the project's original.
        fixture="$(cd "$ARTIFACTS_DIR/fixtures" && pwd)/$(preinstall_fixture_name "$i" "$path")"
        # shellcheck disable=SC2016  # ${1} is a regexp capture for yq, not a shell expansion
        OLD_NS=$(yq '.product.namespace' "$SOURCE_SCENARIO") \
          yq -i '
            (.metadata.namespace | select(. == null or . == strenv(OLD_NS))) = strenv(CTS_PROFILE_NAMESPACE) |
            (.. | select(tag == "!!str")) |= sub("[.]" + strenv(OLD_NS) + "[.]svc([.:/]|$)", "." + strenv(CTS_PROFILE_NAMESPACE) + ".svc${1}")
          ' "$fixture"
        FIXTURE="$fixture" yq -i "$item.path = strenv(FIXTURE)" "$SCENARIO"
        ;;
    esac
  done
}
