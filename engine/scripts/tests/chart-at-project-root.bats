#!/usr/bin/env bats
# chart-at-project-root.bats — vendor_chart() when the project dir IS the chart
# dir (product.chart: .) and the default reports dir lives inside the chart.
#
# Hermetic: the REAL run-scenario.sh runs from a temp engine dir with stub
# kubectl/helm/kind/docker on PATH and stub cluster-up/apply/down scripts.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  SCRIPTS_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ENGINE_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"

  WORK_DIR="$(mktemp -d)"
  export RS_TEST_STATE="$WORK_DIR/state"
  mkdir -p "$RS_TEST_STATE"
  echo "original-context" > "$RS_TEST_STATE/kube-context"
  : > "$RS_TEST_STATE/calls.log"

  BASH_CMD="$(command -v bash)"
  if [ -x /opt/homebrew/bin/bash ]; then
    BASH_CMD=/opt/homebrew/bin/bash
  fi

  FAKE_BIN="$WORK_DIR/bin"
  mkdir -p "$FAKE_BIN"
  cat > "$FAKE_BIN/kubectl" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "config" ] && [ "${2:-}" = "current-context" ]; then
  cat "$RS_TEST_STATE/kube-context"
fi
exit 0
EOF
  cat > "$FAKE_BIN/helm" <<'EOF'
#!/usr/bin/env bash
case "$*" in *"show values"*) echo "{}" ;; esac
exit 0
EOF
  cat > "$FAKE_BIN/kind" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "version" ]; then echo "0.31.0"; fi
exit 0
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/docker"
  chmod +x "$FAKE_BIN"/*

  FAKE_SCRIPTS="$WORK_DIR/engine/scripts"
  mkdir -p "$FAKE_SCRIPTS/lib"
  cp "$SCRIPTS_DIR/run-scenario.sh" "$FAKE_SCRIPTS/"
  for f in "$SCRIPTS_DIR/lib/"*; do
    [ -e "$f" ] || continue
    ln -sf "$f" "$FAKE_SCRIPTS/lib/$(basename "$f")"
  done
  ln -sfn "$ENGINE_DIR/asserts" "$WORK_DIR/engine/asserts"
  for s in cluster-up apply-scenario cluster-down; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_SCRIPTS/$s.sh"
  done
  chmod +x "$FAKE_SCRIPTS"/*.sh

  PROJECT="$WORK_DIR/project"
  mkdir -p "$PROJECT"
  echo "schema_version: 1" > "$PROJECT/helm-testgrid-matrix.yaml"
}

teardown() {
  rm -rf "$WORK_DIR" 2>/dev/null || true
}

_write_chart() {
  local dir="$1"
  mkdir -p "$dir/templates"
  printf 'apiVersion: v2\nname: fake\nversion: 0.1.0\n' > "$dir/Chart.yaml"
  echo "{}" > "$dir/values.yaml"
  echo "kind: ConfigMap" > "$dir/templates/x.yaml"
}

_write_root_project() {
  _write_chart "$PROJECT"
  echo "*.bak" > "$PROJECT/.helmignore"
  mkdir -p "$PROJECT/.git"
  echo "ref: refs/heads/main" > "$PROJECT/.git/HEAD"
}

_write_scenario() {
  local chart="$1"
  mkdir -p "$PROJECT/chart-test/scenarios" "$PROJECT/chart-test/asserts"
  printf '#!/usr/bin/env bash\necho "ASSERTION_RESULT: PASS"\n' > "$PROJECT/chart-test/asserts/probe.sh"
  chmod +x "$PROJECT/chart-test/asserts/probe.sh"
  cat > "$PROJECT/chart-test/scenarios/min.yaml" <<EOF
id: min
cluster: { provider: kind }
product: { chart: $chart, release: fake, namespace: default }
asserts:
  - type: probe
EOF
}

# $1 = reports root, or empty for the default
_run() {
  local env_reports=()
  [ -n "${1:-}" ] && env_reports=(REPORTS_DIR="$1")
  run env PATH="$FAKE_BIN:$PATH" PROJECT_DIR="$PROJECT" "${env_reports[@]}" \
      CLUSTER_NAME=helm-testgrid-matrix-bats-root KEEP_CLUSTER=0 KEEP_ON_FAILURE=0 \
      "$BASH_CMD" "$FAKE_SCRIPTS/run-scenario.sh" "$PROJECT/chart-test/scenarios/min.yaml"
}

_report_dir() {
  find "${1:-$PROJECT/chart-test/reports}" -maxdepth 1 -type d -name 'scenario-min-*' | head -1
}

_assert_root_vendored() {
  [[ "$output" != *"into itself"* ]]
  local rd; rd="$(_report_dir "${1:-}")"
  [ -f "$rd/artifacts/chart/Chart.yaml" ]
  [ -f "$rd/artifacts/chart/templates/x.yaml" ]
  [ ! -e "$rd/artifacts/chart/chart-test" ]
  [ -f "$rd/artifacts/chart/.helmignore" ]
  [ ! -e "$rd/artifacts/chart/.git" ]
  grep -E '^status:' "$rd/result.yaml"
}

@test "root layout: product.chart '.' skips chart-test, keeps .helmignore, drops .git" {
  _write_root_project
  _write_scenario "."
  _run
  _assert_root_vendored
  [[ "$output" == *"Chart vendoring skipped 'chart-test/'"* ]]
}

@test "root layout: product.chart './' behaves the same" {
  _write_root_project
  _write_scenario "./"
  _run
  _assert_root_vendored
}

@test "near miss: chart-test-data inside ./chart is vendored, nothing skipped" {
  _write_chart "$PROJECT/chart"
  mkdir -p "$PROJECT/chart/chart-test-data"
  echo "hello" > "$PROJECT/chart/chart-test-data/notes.txt"
  _write_scenario "./chart"
  _run
  [ "$status" -eq 0 ]
  local rd; rd="$(_report_dir)"
  [ -f "$rd/artifacts/chart/chart-test-data/notes.txt" ]
  [[ "$output" != *"skipped"* ]]
}

@test "root layout with REPORTS_DIR outside the chart: chart-test is vendored" {
  _write_root_project
  _write_scenario "."
  _run "$WORK_DIR/reports-out"
  [ "$status" -eq 0 ]
  [[ "$output" != *"skipped"* ]]
  local rd; rd="$(_report_dir "$WORK_DIR/reports-out")"
  [ -f "$rd/artifacts/chart/chart-test/scenarios/min.yaml" ]
}
