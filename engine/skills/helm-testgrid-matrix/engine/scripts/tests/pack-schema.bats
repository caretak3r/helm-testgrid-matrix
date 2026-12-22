#!/usr/bin/env bats

setup() {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema required"
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCHEMA="$ENGINE/templates/pack.schema.json"
}

@test "both pack axes ship manifests that validate against the local scenario definitions" {
  check-jsonschema --schemafile "$SCHEMA" \
    "$ENGINE"/packs/capabilities/*/*/pack.yaml \
    "$ENGINE"/packs/configurations/*/*/pack.yaml
}

@test "pack schema rejects invalid preinstall, intent, enforcement and assertion fields" {
  local pack="$BATS_TEST_TMPDIR/pack.yaml"
  cat > "$pack" <<'EOF'
preinstall: [{kind: raw_manifest, path: fixtures/setup.yaml}]
intents: {ingress.enable: true}
min_depth: L2
asserts: [{type: pods-ready, namespace: app}]
EOF
  check-jsonschema --schemafile "$SCHEMA" "$pack"
  for change in 'del(.preinstall[0].path)' '.intents.bad = []' '.enforcement = true' \
                'del(.asserts[0].namespace)' '.asserts = []'; do
    yq "$change" "$pack" > "$BATS_TEST_TMPDIR/invalid.yaml"
    run check-jsonschema --schemafile "$SCHEMA" -o JSON "$BATS_TEST_TMPDIR/invalid.yaml"
    [ "$status" -eq 1 ]
    jq -e '.errors | length > 0' <<< "$output"
  done
}
