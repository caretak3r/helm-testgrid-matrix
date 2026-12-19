#!/usr/bin/env bats
# Exercise the real resolver without dispatching a run.

setup() {
  unset PROJECT_DIR SUITE NUM_AGENTS RUN_ID CLUSTER_NAME CTS_SCENARIOS CTS_INCLUDE_CLOUD_NATIVE
  BASH_CMD=bash
  if [ -x /opt/homebrew/bin/bash ]; then
    BASH_CMD=/opt/homebrew/bin/bash
  fi
  cd "$BATS_TEST_TMPDIR" || return 1
  project="$PWD/sample project"
  scenarios="$project/chart-test/scenarios"
  export REPORTS_DIR="$project/chart-test/reports"
  mkdir -p "$scenarios/nested"
  cat > "$project/helm-testgrid-matrix.yaml" <<'YAML'
project: {name: sample}
suites:
  nightly-full: {tag_filter: [nightly]}
  remote: {tag_filter: [remote]}
  quick: {tag_filter: [pr]}
YAML
  echo '{id: first, tags: [nightly]}' > "$scenarios/a.yaml"
  echo '{id: second, tags: [pr, nightly], cluster: {provider: kind}}' > "$scenarios/nested/b.yml"
  echo '{id: other, tags: [weekly]}' > "$scenarios/other.yaml"
  cat > "$scenarios/cloud.yaml" <<'YAML'
id: cloud
tags: [nightly, remote]
tier: authored-only
cluster: {provider: gke}
YAML
}

dispatch() {
  "$BASH_CMD" "$BATS_TEST_DIRNAME/../dispatch-swarm.sh" "sample project" "$@" >stdout 2>stderr
}

@test "porcelain resolves a suite by tag, excludes cloud and writes only id-tab-absolute-path rows" {
  dispatch nightly-full 1 preview --dry-run --porcelain
  printf '%s\t%s\n' first "$scenarios/a.yaml" second "$scenarios/nested/b.yml" >expected
  diff -u expected stdout
  [ ! -e "$REPORTS_DIR" ]
}

@test "porcelain all uses the recursive walk and skips authored-only scenarios" {
  echo '{id: authored, tier: authored-only}' > "$scenarios/authored.yaml"
  dispatch --porcelain all --dry-run
  printf '%s\t%s\n' first "$scenarios/a.yaml" second "$scenarios/nested/b.yml" \
    other "$scenarios/other.yaml" >expected
  diff -u expected stdout
}

@test "porcelain emits no rows when the cloud guard removes the entire suite" {
  dispatch remote --dry-run --porcelain
  [ ! -s stdout ]
  grep -F 'cloud-native' stderr
  [ ! -e "$REPORTS_DIR" ]
}

@test "porcelain honors an explicit scenario list without a CLI banner" {
  export CTS_SCENARIOS="sample project/chart-test/scenarios/other.yaml"
  dispatch nightly-full --dry-run --porcelain
  printf 'other\t%s\n' "$scenarios/other.yaml" >expected
  diff -u expected stdout
}

@test "porcelain requires dry-run before any report directory is created" {
  run dispatch nightly-full --porcelain
  [ "$status" -eq 1 ]
  [ ! -s stdout ]
  grep -F -- '--porcelain requires --dry-run' stderr
  [ ! -e "$REPORTS_DIR" ]
}

@test "plain dry-run keeps the human-readable output byte for byte" {
  dispatch quick 2 preview --dry-run
  cat >expected <<EOF
==> Suite 'quick' matched 1 scenario(s); dispatching to 2 agent(s)
==> 1 local-backend scenario(s) will be dispatched.
==> --dry-run: resolved 1 scenario(s):
  second  ($scenarios/nested/b.yml)
==> --dry-run complete; no dispatch performed.
EOF
  diff -u expected stdout
}
