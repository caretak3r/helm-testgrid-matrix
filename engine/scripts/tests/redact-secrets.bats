#!/usr/bin/env bats
# redact-secrets.bats — Tests for SEC-01: captured Secret manifests carry
# names/types/metadata only, never data/stringData values.
#
# Tests redact_secret_manifest() from engine/scripts/lib/redact-secrets.sh.
# All Secret values below are synthetic.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"

  # shellcheck source=/dev/null
  . "$SCRIPTS_DIR/lib/redact-secrets.sh"

  WORK_DIR="$(mktemp -d)"

  cat > "$WORK_DIR/secrets.yaml" <<'EOF'
apiVersion: v1
kind: List
items:
- apiVersion: v1
  kind: Secret
  type: Opaque
  metadata:
    name: synthetic-opaque
    annotations:
      kubectl.kubernetes.io/last-applied-configuration: '{"data":{"password":"Zm9v"}}'
      example.com/keep: "yes"
  data:
    password: Zm9v
  stringData:
    password: synthetic-plain
- apiVersion: v1
  kind: Secret
  type: kubernetes.io/tls
  metadata:
    name: synthetic-tls
    annotations:
      kubectl.kubernetes.io/last-applied-configuration: '{"stringData":{"password":"synthetic-plain"}}'
  data:
    password: YmFy
  stringData:
    password: synthetic-plain
EOF
}

teardown() {
  rm -rf "$WORK_DIR" 2>/dev/null || true
}

@test "redact: data, stringData and last-applied annotation are stripped" {
  redact_secret_manifest < "$WORK_DIR/secrets.yaml" > "$WORK_DIR/out.yaml"

  yq '.' "$WORK_DIR/out.yaml" >/dev/null

  run grep -c 'password:' "$WORK_DIR/out.yaml"
  [ "$output" = "0" ]
  run grep -c 'last-applied-configuration' "$WORK_DIR/out.yaml"
  [ "$output" = "0" ]
  run grep -cE 'Zm9v|YmFy|synthetic-plain' "$WORK_DIR/out.yaml"
  [ "$output" = "0" ]

  # Unrelated annotations survive.
  [ "$(yq '.items[0].metadata.annotations["example.com/keep"]' "$WORK_DIR/out.yaml")" = "yes" ]
}

@test "redact: Secret names and types survive" {
  redact_secret_manifest < "$WORK_DIR/secrets.yaml" > "$WORK_DIR/out.yaml"

  [ "$(yq '.items[0].metadata.name' "$WORK_DIR/out.yaml")" = "synthetic-opaque" ]
  [ "$(yq '.items[0].type' "$WORK_DIR/out.yaml")" = "Opaque" ]
  [ "$(yq '.items[1].metadata.name' "$WORK_DIR/out.yaml")" = "synthetic-tls" ]
  [ "$(yq '.items[1].type' "$WORK_DIR/out.yaml")" = "kubernetes.io/tls" ]
}

@test "redact: empty list passes through" {
  printf 'apiVersion: v1\nkind: List\nitems: []\n' > "$WORK_DIR/empty.yaml"

  run redact_secret_manifest < "$WORK_DIR/empty.yaml"
  [ "$status" -eq 0 ]

  printf '%s\n' "$output" > "$WORK_DIR/out.yaml"
  [ "$(yq '.items | length' "$WORK_DIR/out.yaml")" = "0" ]
}

@test "redact: unparsable input exits non-zero" {
  printf 'not: [yaml' > "$WORK_DIR/garbage.yaml"

  run redact_secret_manifest < "$WORK_DIR/garbage.yaml"
  [ "$status" -ne 0 ]
}
