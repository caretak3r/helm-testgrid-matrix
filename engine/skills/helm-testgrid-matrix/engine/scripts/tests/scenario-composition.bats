#!/usr/bin/env bats
# Full dispatcher, runner, installer and assertion scripts. No cluster tools.

setup() {
  SCRIPTS="$BATS_TEST_DIRNAME/.."
  export PROJECT_DIR="$BATS_TEST_TMPDIR/shop project" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" LOG="$BATS_TEST_TMPDIR/calls"
  export HELM_REPOSITORY_CONFIG="$BATS_TEST_TMPDIR/repositories.yaml"
  unset KUBE_CONTEXT CTS_PROFILE_NAMESPACE RUN_ID SUITE CTS_SCENARIOS FAIL_AT
  local root="$PROJECT_DIR/chart-test" bin="$BATS_TEST_TMPDIR/bin" pack tool
  INPUT="$root/scenarios/shop.yaml"
  MAP="$root/values-map.yaml"
  mkdir -p "$bin" "$root/scenarios" "$root/asserts" "$PROJECT_DIR/chart"
  echo 'project: {name: shop}' > "$PROJECT_DIR/helm-testgrid-matrix.yaml"
  echo 'name: app' > "$PROJECT_DIR/chart/Chart.yaml"
  echo 'probe: L2' > "$root/asserts/registry.yaml"
  cat > "$root/asserts/probe.sh" <<'SH'
set -eu
echo "probe $ASSERT_NAME $ASSERT_INDEX" >> "$LOG"
yq -e '.product.set.replicas == 2 and .product.set.enabled == false and
  .product.set.label == "true" and .asserts[env(ASSERT_INDEX)].namespace == strenv(NAMESPACE)' "$1"
[[ $ASSERT_NAME != "${FAIL_AT:-}" ]]
SH
  chmod +x "$root/asserts/probe.sh"
  for pack in capabilities/test/{one,two} configurations/test/{three,four,five}; do
    local dir="$root/packs/$pack" name="${pack##*/}"
    mkdir -p "$dir/fixtures"
    cat > "$dir/pack.yaml" <<YAML
preinstall: []
intents: {}
min_depth: L2
asserts: [{type: probe, name: $name, namespace: \$product}]
YAML
    if [[ "$name" == one || "$name" == two ]]; then
      echo "owner: $name" > "$dir/fixtures/values.yaml"
      NAME="$name" yq -i '.preinstall = [{"chart":"x/addon","release":strenv(NAME),
          "namespace":"$product","values":"fixtures/values.yaml"}] |
          .intents = {"scale":2}' "$dir/pack.yaml"
    fi
  done
  local last="$root/packs/configurations/test/five"
  printf '#!/bin/sh\necho smoke >> "$LOG"\n' > "$last/fixtures/test.sh"
  chmod +x "$last/fixtures/test.sh"
  yq -i '.intents = {"mode":"true"} |
    .asserts += [{"type":"smoke-script","path":"fixtures/test.sh"}]' "$last/pack.yaml"
  cat > "$MAP" <<'YAML'
schema_version: 1
intents:
  scale: {path: replicas}
  mode: {path: label}
  feature: {path: enabled}
YAML
  cat > "$INPUT" <<'YAML'
---
id: shop
product:
  chart: ./chart
  release: demo
  namespace: app
  intents: {feature: true}
  set: {enabled: false}
capabilities: [{ref: test/one}, {ref: test/two}]
configurations: [{ref: test/three}, {ref: test/four}, {ref: test/five}]
asserts: []
YAML
  cat > "$bin/stub" <<'SH'
#!/usr/bin/env bash
echo "${0##*/} $*" >> "$LOG"
case "${0##*/} $*" in
  "helm show values "*) echo '{}' ;;
  "helm "*"upgrade --install "*x/addon*)
    [[ $1 != --kube-context ]] || shift 2
    release=$3
    while [[ $# -gt 1 && $1 != -f ]]; do shift; done
    [[ $1 == -f && $(yq .owner "$2") == "$release" ]] ;;
  "kubectl config view "*) printf 'apiVersion: v1\nkind: Config\n' ;;
  "kubectl "*"get crd -o name") exit 0 ;;
  "kubectl "*"get crd "*) exit 1 ;;
esac
SH
  chmod +x "$bin/stub"
  for tool in helm kubectl kind minikube docker k3d; do ln -s stub "$bin/$tool"; done
}

@test "two capabilities and three configurations run in order and replay without packs or map" {
  local original result bundle
  original=$(cat "$INPUT")
  run bash "$SCRIPTS/dispatch-swarm.sh" "$PROJECT_DIR" all 1 run-packs --run
  echo "$output" >&2
  [ "$status" -eq 0 ]
  [ "$(cat "$INPUT")" = "$original" ]
  yq -o=json '.' "$REPORTS_DIR/run-packs/scenarios-snapshot.yaml" | jq -e '
    .scenarios[0] | .id=="shop" and .cluster.provider=="kind" and
    .capabilities[1].ref=="test/two" and .configurations[2].ref=="test/five"'
  result=$(find "$REPORTS_DIR/run-packs" -path '*/scenario-*/result.yaml')
  [ "$(yq '.scenario_path' "$result")" = "chart-test/scenarios/shop.yaml" ]
  [ "$(yq '.project_dir' "$result")" = "shop project" ]
  [ "$(yq '.project.dir' "$REPORTS_DIR/run-packs/run-meta.yaml")" = "shop project" ]
  [ -z "$(grep -rlF "$BATS_TEST_TMPDIR/shop project" "$REPORTS_DIR/run-packs" --include='*.yaml' --include='*.md')" ]
  yq -o=json '.' "$result" | jq -e '.provider=="kind" and .status=="PASS" and
    [.asserts[].pack] == ["capabilities/test/one","capabilities/test/two",
      "configurations/test/three","configurations/test/four","configurations/test/five",
      "configurations/test/five"] and all(.asserts[]; .status=="PASS")'
  diff -u - <(grep -E '^(probe |smoke$)' "$LOG") <<'EOF'
probe one 0
probe two 1
probe three 2
probe four 3
probe five 4
smoke
EOF
  grep 'upgrade --install demo ' "$LOG" | grep -F -- '--set-json replicas=2 --set-json label="true" --set-json enabled=true --set-json enabled=false'
  bundle="${result%/*}/artifacts"
  yq -o=json '.' "$bundle/scenario.yaml" | jq -e '
    .product.set == {replicas:2, label:"true", enabled:false} and .product.intents == null and
    .capabilities == null and .configurations == null and [.cluster.preinstall[].release]==["one","two"]'
  [ -x "$bundle/$(yq '.asserts[5].path' "$bundle/scenario.yaml")" ]
  mv -f "$PROJECT_DIR" "$BATS_TEST_TMPDIR/moved"
  run env PROJECT_DIR="$bundle" bash "$SCRIPTS/apply-scenario.sh" "$bundle/scenario.yaml"
  [ "$status" -eq 0 ]
  grep '^helm upgrade --install demo ' "$LOG" | grep -F -- '--set-json replicas=2 --set-json label="true" --set-json enabled=false'
}

@test "a profile binds the expanded product namespace and pack manifests exactly once" {
  local dir="$PROJECT_DIR/chart-test/packs/configurations/test/three" bundle ns
  echo 'metadata: {namespace: app}' > "$dir/fixtures/input.yaml"
  yq -i '.preinstall = [{"kind":"raw_manifest","path":"fixtures/input.yaml","namespace":"$product"}]' "$dir/pack.yaml"
  run bash "$SCRIPTS/dispatch-swarm.sh" "$PROJECT_DIR" all 1 run-profile --profile vanilla --run
  echo "$output" >&2
  [ "$status" -eq 0 ]
  bundle=$(find "$REPORTS_DIR/run-profile" -type d -name artifacts)
  ns=$(yq '.product.namespace' "$bundle/scenario.yaml")
  [[ "$ns" == htm-* ]]
  [ "$(yq '.metadata.namespace' "$bundle/$(yq '.cluster.preinstall[2].path' "$bundle/scenario.yaml")")" = "$ns" ]
  [ "$(yq '.metadata.namespace' "$dir/fixtures/input.yaml")" = app ]
  [ "$(grep -c 'upgrade --install one x/addon' "$LOG")" -eq 1 ]
  [ "$(grep -c '^probe ' "$LOG")" -eq 5 ]
  grep -F "delete namespace $ns " "$LOG"
}

@test "failed pack checks retain attribution and scenario checks still run last" {
  export FAIL_AT=three
  yq -i '.asserts = [{"type":"probe","namespace":"app","name":"extra"}]' "$INPUT"
  run bash "$SCRIPTS/run-scenario.sh" "$INPUT"
  [ "$status" -eq 1 ]
  yq -o=json '.' "$REPORTS_DIR"/scenario-*/result.yaml | jq -e '
    .status=="FAIL" and .asserts[2].status=="FAIL" and .asserts[2].pack=="configurations/test/three"
    and .asserts[6].name=="extra" and .asserts[6].status=="PASS" and (.asserts[6] | has("pack") | not)'
}

@test "standalone apply resolves all pack intents before installing prerequisites" {
  run bash "$SCRIPTS/apply-scenario.sh" "$INPUT"
  [ "$status" -eq 0 ]
  [ "$(awk '/^helm upgrade --install/{print $4}' "$LOG")" = $'one\ntwo\ndemo' ]
  grep '^helm upgrade --install demo ' "$LOG" | grep -F -- '--set-json replicas=2 --set-json label="true" --set-json enabled=true --set-json enabled=false'
}

@test "unknown pack intents fail before any command even for a shared profile" {
  yq -i 'del(.intents.mode)' "$MAP"
  for script in run-scenario apply-scenario; do
    run bash "$SCRIPTS/$script.sh" "$INPUT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"intent 'mode' not present"* ]]
  done
  run bash "$SCRIPTS/dispatch-swarm.sh" "$PROJECT_DIR" all --profile vanilla --run
  [ "$status" -eq 1 ]
  [[ "$output" == *"intent 'mode' not present"* ]]
  [ ! -e "$LOG" ]
}

@test "unsupported pack intents skip with the original source and declared gap" {
  yq -i 'del(.intents.mode) | .unsupported = [{"intent":"mode","reason":"no label"}]' "$MAP"
  for script in run-scenario apply-scenario; do
    run bash "$SCRIPTS/$script.sh" "$INPUT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"SKIP: intent 'mode'"* ]]
  done
  yq -o=json '.' "$REPORTS_DIR"/scenario-*/result.yaml | jq -e '
    .status=="SKIP" and .asserts==[] and .unsupported_intents==[{intent:"mode",reason:"no label"}]'
  run bash "$SCRIPTS/dispatch-swarm.sh" "$PROJECT_DIR" all 1 run-gaps --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.skip == 1 and .pass == 0' "$REPORTS_DIR/run-gaps/result.yaml"
  [ ! -e "$LOG" ]
}

@test "v1 aliases and empty axes run unchanged without calling the pack loader" {
  cat > "$INPUT" <<'YAML'
---
id: legacy
integration: local
capability: base
capabilities: []
configurations: []
cluster: {provider: kind}
product: {chart: ./chart, release: demo, namespace: app, set: {replicas: 2, enabled: false, label: "true"}}
asserts: [{type: probe, name: old, namespace: app}]
YAML
  printf '#!/bin/sh\necho uv >> "$LOG"\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/uv"
  chmod +x "$BATS_TEST_TMPDIR/bin/uv"
  run bash "$SCRIPTS/dispatch-swarm.sh" "$PROJECT_DIR" all 1 run-legacy
  [ "$status" -eq 0 ]
  yq -e '.scenarios[0].id == "legacy"' "$REPORTS_DIR/run-legacy/scenarios-snapshot.yaml"
  run bash "$SCRIPTS/run-scenario.sh" "$INPUT"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^uv$' "$LOG")" -eq 0 ]
  yq -o=json '.' "$REPORTS_DIR"/scenario-*/result.yaml | jq -e '
    .status=="PASS" and .asserts[0].name=="old" and (.asserts[0] | has("pack") | not)'
}

@test "an empty loader response cannot turn a pack-only scenario into a false pass" {
  printf '#!/bin/sh\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/uv"
  chmod +x "$BATS_TEST_TMPDIR/bin/uv"
  yq -i '.cluster = {"provider":"kind"} | del(.product.intents)' "$INPUT"
  for script in run-scenario apply-scenario; do
    run bash "$SCRIPTS/$script.sh" "$INPUT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"incomplete scenario pack plan"* ]]
    [ ! -e "$LOG" ]
  done
}
