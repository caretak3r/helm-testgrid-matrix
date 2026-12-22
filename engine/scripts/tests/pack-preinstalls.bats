#!/usr/bin/env bats

setup() {
  SCRIPTS="$BATS_TEST_DIRNAME/.."
  export PROJECT_DIR="$BATS_TEST_TMPDIR/sample project" REPORTS_DIR="$BATS_TEST_TMPDIR/reports"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" LOG="$BATS_TEST_TMPDIR/calls"
  export HELM_REPOSITORY_CONFIG="$BATS_TEST_TMPDIR/repositories.yaml"
  unset CTS_SCENARIOS SUITE KUBE_CONTEXT
  SCENARIO="$PROJECT_DIR/chart-test/scenarios/nested/test.yaml"
  ADDON="$PROJECT_DIR/chart-test/packs/configurations/test/policy"
  mkdir -p "${SCENARIO%/*}" "$ADDON/fixtures" "$BATS_TEST_TMPDIR/bin"
  echo 'project: {name: sample}' > "$PROJECT_DIR/helm-testgrid-matrix.yaml"
  cat > "$SCENARIO" <<'YAML'
id: mixed
cluster:
  provider: kind
  preinstall: [{chart: repo/base, release: base, namespace: app}]
product: {chart: ./chart, namespace: app, release: sample}
capabilities: [{ref: certificates/cert-manager}]
configurations: [{ref: test/policy}]
asserts: []
YAML
  cat > "$ADDON/pack.yaml" <<'YAML'
preinstall:
  - {kind: raw_manifest, path: fixtures/setup.yaml}
  - {chart: repo/policy, release: policy, namespace: $product}
intents: {}
min_depth: L2
asserts: [{type: pods-ready, namespace: $product}]
YAML
  echo 'kind: ConfigMap' > "$ADDON/fixtures/setup.yaml"
  cat > "$BATS_TEST_TMPDIR/bin/stub" <<'SH'
#!/usr/bin/env bash
echo "${0##*/} $*" >> "$LOG"
case "${0##*/} $*" in
  "helm upgrade --install cert-manager "*)
    [[ "$*" == *' -f '* ]] || exit 1
    while [[ "$1" != -f ]]; do shift; done
    yq -e '.installCRDs == true' "$2" ;;
  "helm "*|"kubectl "*) exit 0 ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/stub"
  for tool in helm kubectl kind minikube docker k3d; do
    ln -s stub "$BATS_TEST_TMPDIR/bin/$tool"
  done
}

conflict() {
  yq -i '.preinstall[1].release = "cert-manager" | .preinstall[1].namespace = "cert-manager"' "$ADDON/pack.yaml"
}

@test "sweep checks cross-pack release collisions without installing anything" {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema required"
  run bash "$SCRIPTS/sweep-scenarios.sh" --root "$PROJECT_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 passed, 0 failed"* ]]
  conflict
  run bash "$SCRIPTS/sweep-scenarios.sh" --root "$PROJECT_DIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"preinstall conflict"*cert-manager/cert-manager*test/policy* ]]
  [[ "$output" == *"0 passed, 1 failed"* ]]
  [ ! -e "$LOG" ]
}

@test "preinstall-only applies explicit and pack items in order with pack-local fixtures" {
  local original
  original=$(cat "$SCENARIO")
  unset PROJECT_DIR
  run bash "$SCRIPTS/apply-scenario.sh" --preinstall-only "$SCENARIO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Applying 4 preinstall item(s)"* ]]
  [ "$(cat "$SCENARIO")" = "$original" ]
  [ "$(grep -E '^(helm upgrade|kubectl apply)' "$LOG" | awk '{print $1,$4}')" = 'helm base
helm cert-manager
kubectl --force-conflicts
helm policy' ]
  grep -F -- "-f $(cd "$ADDON" && pwd -P)/fixtures/setup.yaml" "$LOG"
  grep -F 'policy repo/policy --namespace app ' "$LOG"
}

@test "a late conflict stops the runner, replay and preinstall-only before any cluster calls" {
  conflict
  for script in run-scenario apply-scenario; do
    run bash "$SCRIPTS/$script.sh" "$SCENARIO"
    [ "$status" -eq 1 ]
    [[ "$output" == *"preinstall conflict"* ]]
  done
  run bash "$SCRIPTS/apply-scenario.sh" --preinstall-only "$SCENARIO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"preinstall conflict"* ]]
  [ ! -e "$LOG" ]
  [ ! -e "$REPORTS_DIR" ]
}

@test "nested scenarios without a project config use the same consumer packs as the sweep" {
  conflict
  mv -f "$PROJECT_DIR/helm-testgrid-matrix.yaml" "$BATS_TEST_TMPDIR/unused.yaml"
  unset PROJECT_DIR
  for script in run-scenario apply-scenario; do
    run bash "$SCRIPTS/$script.sh" "$SCENARIO"
    [ "$status" -eq 1 ]
    [[ "$output" == *"preinstall conflict"*test/policy* ]]
  done
  [ ! -e "$LOG" ]
}

@test "nested v1 scenarios without a project config keep chart-test as the project directory" {
  mv -f "$PROJECT_DIR/helm-testgrid-matrix.yaml" "$BATS_TEST_TMPDIR/unused.yaml"
  mkdir -p "$PROJECT_DIR/chart-test/fixtures"
  echo 'kind: ConfigMap' > "$PROJECT_DIR/chart-test/fixtures/x.yaml"
  yq -i '.cluster.preinstall += [{"kind": "raw_manifest", "path": "fixtures/x.yaml", "namespace": "app"}]' "$SCENARIO"
  unset PROJECT_DIR
  run bash "$SCRIPTS/apply-scenario.sh" --preinstall-only "$SCENARIO"
  [ "$status" -eq 0 ]
  [[ "$output" == *"==> PROJECT_DIR=$BATS_TEST_TMPDIR/sample project/chart-test"* ]]
  grep -F -- "-f $BATS_TEST_TMPDIR/sample project/chart-test/fixtures/x.yaml" "$LOG"
  grep -F "policy repo/policy" "$LOG"
}

@test "invalid or repeated pack lists cannot silently fall back to explicit prerequisites" {
  local input="$BATS_TEST_TMPDIR/invalid.yaml"
  for declarations in 'capabilities: {}' $'capabilities: [{ref: test/missing}]\ncapabilities: []'; do
    sed '/^capabilities:/,$d' "$SCENARIO" > "$input"
    printf '%s\nasserts: [{type: pods-ready, namespace: app}]\n' "$declarations" >> "$input"
    run bash "$SCRIPTS/apply-scenario.sh" --preinstall-only "$input"
    [ "$status" -eq 1 ]
    [[ "$output" == *"unresolved scenario pack"* ]]
    [ ! -e "$LOG" ]
  done
  yq '.capabilities = [] | .configurations = [] | .asserts = [{"type":"pods-ready","namespace":"app"}]' "$SCENARIO" > "$input"
  ln -s stub "$BATS_TEST_TMPDIR/bin/uv"
  run bash "$SCRIPTS/apply-scenario.sh" --preinstall-only "$input"
  [ "$status" -eq 0 ]
  grep -F 'helm upgrade --install base repo/base' "$LOG"
  run grep -q '^uv ' "$LOG"
  [ "$status" -eq 1 ]
}

@test "dispatch checks all selected packs before creating a profile cluster" {
  conflict
  echo 'id: first
cluster: {provider: kind}
product: {chart: ./chart, namespace: app, release: sample}
asserts: [{type: pods-ready, namespace: app}]' > "${SCENARIO%/*}/first.yaml"
  run bash "$SCRIPTS/dispatch-swarm.sh" "$PROJECT_DIR" all --profile vanilla --run
  [ "$status" -ne 0 ]
  [[ "$output" == *"preinstall conflict"* ]]
  [ ! -e "$LOG" ]
  [ ! -e "$REPORTS_DIR" ]
}
