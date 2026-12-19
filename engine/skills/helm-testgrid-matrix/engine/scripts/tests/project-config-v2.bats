#!/usr/bin/env bats

setup() {
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SKILL="$ENGINE/skills/helm-testgrid-matrix"
  [ -d "$SKILL" ] || SKILL="$ENGINE/.."
  unset SUITE CTS_SCENARIOS CTS_INCLUDE_CLOUD_NATIVE
  export PROJECT_DIR="$BATS_TEST_TMPDIR/my project"
  CFG="$PROJECT_DIR/helm-testgrid-matrix.yaml"
  extra="$PROJECT_DIR/vendor/cases repo"
  mkdir -p "$PROJECT_DIR/primary/sub" "$extra" "$PROJECT_DIR/chart-test"
  cat > "$CFG" <<'YAML'
schema_version: 2
scenarios_dir: primary
scenario_sources: [primary/sub, vendor/cases repo]
values_map: chart-test/my map.yaml
suites:
  quick: {tag_filter: [fast]}
YAML
  cat > "$extra/other.yml" <<'YAML'
id: other
cluster: {provider: kind}
product: {chart: chart, namespace: test, release: app}
asserts: [{type: pods-ready, namespace: test}]
tags: [fast]
YAML
  sed 's/id: other/id: one/;s/fast/slow/' "$extra/other.yml" > "$PROJECT_DIR/primary/sub/one.yaml"
}

@test "dispatch discovers checked-out scenarios once and applies suite tags" {
  run bash "$ENGINE/scripts/dispatch-swarm.sh" "$PROJECT_DIR" all --dry-run --porcelain
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'one\t%s\nother\t%s' "$PROJECT_DIR/primary/sub/one.yaml" "$extra/other.yml")" ]
  run bash "$ENGINE/scripts/dispatch-swarm.sh" "$PROJECT_DIR" quick --dry-run --porcelain
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'other\t%s' "$extra/other.yml")" ]
}

@test "legacy projects retain a single source and ignore v2 settings" {
  for version in 'schema_version: 1' '# unversioned'; do
    printf '%s\n%s\n%s\n' "$version" 'scenarios_dir: primary' 'scenario_sources: [missing]' > "$CFG"
    run bash "$ENGINE/scripts/dispatch-swarm.sh" "$PROJECT_DIR" all --dry-run --porcelain
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf 'one\t%s' "$PROJECT_DIR/primary/sub/one.yaml")" ]
  done
}

@test "dispatch rejects bad or missing sources before emitting partial results" {
  ln -s "$BATS_TEST_TMPDIR" "$PROJECT_DIR/outside"
  for sources in 'bad' '[missing]' '[../escape]' '[outside]' '[https://example.com/remote]'; do
    sed -i.bak "s|^scenario_sources:.*|scenario_sources: $sources|" "$CFG"
    run bash "$ENGINE/scripts/dispatch-swarm.sh" "$PROJECT_DIR" all --dry-run --porcelain
    [ "$status" -ne 0 ]
    [[ "$output" != *$'one\t'* ]]
  done
}

@test "sweep checks v2 config, custom map and additional scenario directories" {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema unavailable"
  local sweep="$ENGINE/scripts/sweep-scenarios.sh"
  echo 'schema_version: 99' > "$PROJECT_DIR/chart-test/values-map.yaml"
  echo '{schema_version: 1, intents: {}}' > "$PROJECT_DIR/chart-test/my map.yaml"
  run bash "$sweep" --root "$PROJECT_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 passed, 0 failed"* ]]
  echo 'schema_version: 99' > "$PROJECT_DIR/chart-test/my map.yaml"
  run bash "$sweep" --root "$PROJECT_DIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *"FAIL: $PROJECT_DIR/chart-test/my map.yaml"* ]]
  echo '{schema_version: 1, intents: {}}' > "$PROJECT_DIR/chart-test/my map.yaml"
  echo 'registries: ["https://hidden@example.com"]' >> "$CFG"
  run bash "$sweep" --root "$PROJECT_DIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *"registries"* ]]
  [[ "$output" != *"hidden"* ]]
}

@test "skill scaffolds v2 for both standard chart layouts and preserves existing config" {
  command -v envsubst >/dev/null || skip "envsubst unavailable"
  for chart in . chart; do
    local root="$BATS_TEST_TMPDIR/project-$chart"
    mkdir -p "$root/$chart"
    echo 'name: widget' > "$root/$chart/Chart.yaml"
    bash "$SKILL/scripts/scaffold-chart-test.sh" "$root"
    local cfg="$root/helm-testgrid-matrix.yaml"
    [ "$(yq '.schema_version' "$cfg")" = 2 ]
    [ "$(yq '.chart_dir' "$cfg")" = "$chart" ]
    [ "$(yq '.values_map' "$cfg")" = chart-test/values-map.yaml ]
    echo 'schema_version: 1' > "$cfg"
    bash "$SKILL/scripts/scaffold-chart-test.sh" "$root"
    [ "$(cat "$cfg")" = 'schema_version: 1' ]
  done
}
