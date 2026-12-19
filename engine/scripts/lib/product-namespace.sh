#!/usr/bin/env bash
# Shared by the runner and standalone replay. Direct calls can bypass the
# schema sweep. Validate before cluster access and emit one key=value per line.
product_namespace_labels() {
  local config
  config=$(yq -o=json -I0 '.product | select(has("namespace_labels")) | pick(["namespace", "namespace_labels"])' "$1") || return 1
  [ -n "$config" ] || return 0
  # Use the schema patterns with single-line anchors to reject embedded flags.
  jq -rs --slurpfile schema "$ENGINE_DIR/templates/scenario.schema.json" '
    $schema[0].properties.product.properties.namespace_labels as $rules |
    def valid_label:
      (.key | test($rules.propertyNames.pattern; "s")) and
      (.value | type == "string" and test($rules.additionalProperties.pattern; "s"));
    if length != 1 then error("expected one product.namespace_labels map") else .[0] end |
    if (.namespace | type != "string" or (test("\\A[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\\z") | not))
    then error("invalid product.namespace for namespace labels")
    elif (.namespace_labels | type != "object" or any(to_entries[]; valid_label | not))
    then error("invalid product.namespace_labels: expected Kubernetes label keys and string values")
    else .namespace_labels | to_entries[] | "\(.key)=\(.value)" end
  ' <<< "$config"
}

ensure_product_namespace() {
  local ns="$1" labels="$2"
  local -a args
  kubectl_ctx get ns "$ns" >/dev/null 2>&1 || kubectl_ctx create ns "$ns" >/dev/null || return 1
  [ -n "$labels" ] || return 0
  mapfile -t args <<< "$labels"
  # An identical label is idempotent. Never overwrite a conflicting policy.
  kubectl_ctx label namespace "$ns" "${args[@]}"
}
