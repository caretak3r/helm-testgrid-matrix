#!/usr/bin/env bash
# Shared by run-scenario and standalone product replay. Direct calls can
# bypass the schema sweep, so reject invalid steps before cluster access.
load_product_lifecycle() {
  local config fields source
  local -a steps
  UPGRADE_CHART="" UPGRADE_VERSION="" IDEMPOTENCY=false ROLLBACK=false
  config=$(yq -o=json -I0 'select(has("lifecycle")) | .lifecycle' "$SCENARIO") || return 1
  [[ -n "$config" ]] || return 0

  if ! fields=$(jq -ers '
    def valid_source:
      type == "object" and keys == ["chart", "version"] and
      (.chart | type == "string" and test("^(?!.*[\\x00-\\x1f])[^\\s-].*$"; "s")) and
      (.version | type == "string" and test("\\A[a-zA-Z0-9][a-zA-Z0-9._+-]*\\z"));
    select(length == 1) | .[0] |
    select(type == "object" and (keys - ["upgrade_from", "idempotency", "rollback"]) == [] and
      (has("upgrade_from") == false or (.upgrade_from | valid_source)) and
      (has("idempotency") == false or (.idempotency | type == "boolean")) and
      (has("rollback") == false or (.rollback | type == "boolean")) and
      (.rollback != true or has("upgrade_from"))) |
    (.upgrade_from.chart // ""), (.upgrade_from.version // ""),
    ((.idempotency // false) | tostring), ((.rollback // false) | tostring)' <<< "$config"); then
    echo "ERROR: invalid lifecycle. Use upgrade_from {chart, version} and boolean idempotency and rollback. Rollback requires upgrade_from." >&2
    return 1
  fi
  mapfile -t steps <<< "$fields"
  UPGRADE_CHART="${steps[0]}"
  UPGRADE_VERSION="${steps[1]}"
  # shellcheck disable=SC2034  # Both callers select the next steps from these flags.
  IDEMPOTENCY="${steps[2]}" ROLLBACK="${steps[3]}"

  # Helm ignores --version for local charts. Verify the source before
  # installing it and keep remote references intact for Helm.
  case "$UPGRADE_CHART" in
    ""|*://*) return 0 ;;
    /*) source="$UPGRADE_CHART" ;;
    ./*|../*) source="$PROJECT_DIR/$UPGRADE_CHART" ;;
    *) source="$PROJECT_DIR/$UPGRADE_CHART"; [[ -e "$source" ]] || return 0 ;;
  esac
  local version
  if [[ -d "$source" ]]; then
    version=$(yq '.version' "$source/Chart.yaml") || return 1
  elif [[ -f "$source" ]]; then
    version=$(helm show chart "$source" | yq '.version') || return 1
  else
    echo "ERROR: lifecycle.upgrade_from.chart not found: $source" >&2
    return 1
  fi
  if [[ "$version" != "$UPGRADE_VERSION" ]]; then
    echo "ERROR: lifecycle.upgrade_from.version does not match $source" >&2
    return 1
  fi
  UPGRADE_CHART="$source"
}

install_upgrade_source() {
  # A fresh install refuses an existing release and fixes the rollback
  # target at revision 1 even if an idempotency run adds another revision.
  helm_ctx install "$PRODUCT_RELEASE" "$UPGRADE_CHART" --version "$UPGRADE_VERSION" \
    --namespace "$PRODUCT_NS" --wait --timeout "$HELM_TIMEOUT"
}

_release_manifest() {
  # Manifest data can include Secrets. Do not print it or write a diff.
  helm_ctx get manifest "$PRODUCT_RELEASE" --namespace "$PRODUCT_NS" 2>/dev/null
}

check_product_idempotency() {
  local before after
  if ! before=$(_release_manifest) || [[ ! "$before" =~ [^[:space:]] ]]; then
    echo "ERROR: cannot read Helm manifest before reapply" >&2
    return 1
  fi
  # Reuse the exact target arguments, but never recreate a missing release.
  if [[ "$2" == --install ]]; then
    shift 2
    set -- upgrade "$@"
  fi
  helm_ctx "$@" || return 1
  if ! after=$(_release_manifest) || [[ ! "$after" =~ [^[:space:]] ]]; then
    echo "ERROR: cannot read Helm manifest after reapply" >&2
    return 1
  fi
  if [[ "$before" != "$after" ]]; then
    echo "ERROR: Helm release manifest changed on reapply" >&2
    return 1
  fi
  echo "==> Helm release manifest unchanged on reapply"
}
