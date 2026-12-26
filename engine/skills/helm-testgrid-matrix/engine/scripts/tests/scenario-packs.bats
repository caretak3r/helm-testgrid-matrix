#!/usr/bin/env bats

setup() {
  SCRIPTS="$BATS_TEST_DIRNAME/.."
  SCHEMA="$SCRIPTS/../templates/scenario.schema.json"
  SCENARIO="$BATS_TEST_TMPDIR/scenario.yaml"
  cat > "$SCENARIO" <<'EOF'
id: secure-ingress
cluster: {provider: kind}
product: {chart: ./chart, release: app, namespace: app}
asserts: [{type: pods-ready, namespace: app}]
EOF
}

validate() {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema required"
  check-jsonschema --schemafile "$SCHEMA" -o JSON "$SCENARIO"
}

@test "both deprecated v1 aliases can coexist with each other and v2 fields" {
  printf 'integration: cert-manager\ncapability: scheme-enforced\n' >> "$SCENARIO"
  validate
  printf 'capabilities: []\nconfigurations: []\n' >> "$SCENARIO"
  validate
  jq -e '.properties | .integration.deprecated and .capability.deprecated' "$SCHEMA"
}

@test "WS1 accepts multiple packs on both axes and no scenario-specific assertions" {
  cat > "$SCENARIO" <<'EOF'
id: customer-replica-secure-ingress
product: {chart: ./chart, release: app, namespace: app}
capabilities:
  - ref: certificates/cert-manager
  - ref: ingress-controllers/nginx
configurations:
  - ref: security-context/restricted
  - ref: network-policy/default-deny
  - ref: scheduling/node-selector
asserts: []
EOF
  validate
}

@test "either pack list can be used alone with explicit cluster and assertions" {
  for axis in capabilities configurations; do
    yq -i ".$axis = [{\"ref\": \"group/pack\"}]" "$SCENARIO"
    validate
    yq -i "del(.$axis)" "$SCENARIO"
  done
}

@test "empty lists cannot bypass the v1 cluster and assertion requirements" {
  printf 'capabilities: []\nconfigurations: []\n' >> "$SCENARIO"
  validate
  yq -i 'del(.cluster) | .asserts = []' "$SCENARIO"
  run validate
  [ "$status" -eq 1 ]
  jq -e 'any(.errors[]; .path == "$.asserts") and any(.errors[]; .message | contains("cluster"))' <<< "$output"
}

@test "pack lists reject scalars, malformed refs, traversal and extra fields" {
  validate
  for axis in capabilities configurations; do
    for invalid in 'group/name' '[group/name]' '[{}]' '[{ref: 1}]' '[{ref: ""}]' \
                   '[{ref: ../name}]' '[{ref: group/name, typo: true}]'; do
      echo "$axis: $invalid" >> "$SCENARIO"
      run validate
      [ "$status" -eq 1 ]
      jq -e --arg axis "$axis" 'any(.errors[]; .path | startswith("$." + $axis))' <<< "$output"
      yq -i "del(.$axis)" "$SCENARIO"
    done
  done
}

@test "unresolved packs stop run and standalone apply before cluster access" {
  export PROJECT_DIR="$BATS_TEST_TMPDIR" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export PATH="$PROJECT_DIR/bin:$PATH"
  mkdir -p "$PROJECT_DIR/bin"
  cat > "$PROJECT_DIR/bin/blocked" <<'EOF'
#!/bin/sh
touch "$PROJECT_DIR/called"
exit 1
EOF
  chmod +x "$PROJECT_DIR/bin/blocked"
  for tool in helm kubectl kind docker minikube; do
    ln -s blocked "$PROJECT_DIR/bin/$tool"
  done
  for axis in capabilities configurations; do
    echo "$axis: [{ref: group/unknown}]" >> "$SCENARIO"
    for script in run-scenario apply-scenario; do
      run bash "$SCRIPTS/$script.sh" "$SCENARIO"
      [ "$status" -eq 1 ]
      [[ "$output" == *"unresolved scenario pack"* ]]
      [ ! -e "$PROJECT_DIR/called" ]
    done
    yq -i "del(.$axis)" "$SCENARIO"
  done
}
