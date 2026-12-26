#!/usr/bin/env bats

setup() {
  # Both source and bundled tests exercise the repository's release workflow.
  root="$(git -C "$BATS_TEST_DIRNAME" rev-parse --show-toplevel)"
  workflow="$root/.github/workflows/release.yml"
  export RUNNER_TEMP="$BATS_TEST_TMPDIR" GITHUB_REPOSITORY=example/matrix
  export GITHUB_REF_NAME=v1.0.0
  export PATH="$RUNNER_TEMP/bin:$PATH"
  mkdir "$RUNNER_TEMP/bin"
  cat > "$RUNNER_TEMP/bin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$RUNNER_TEMP/calls"
case "$1" in
  api) cat "$RUNNER_TEMP/runs.json" ;;
  release) test "$2" = create ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$RUNNER_TEMP/bin/gh"

  # Synthetic history in a private repository. No remote or user identity required.
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  git init -q -b main "$RUNNER_TEMP/repo" || return
  cd "$RUNNER_TEMP/repo" || return
  skill=engine/skills/helm-testgrid-matrix
  {
    for subject in 'feat: old' 'fix(cli): one' 'merge branch' 'feat!: two' 'fix: three'; do
      printf 'commit refs/heads/main\ncommitter Test <test@example.org> 1700000000 +0000\n'
      printf 'data %s\n%s\n' "${#subject}" "$subject"
    done
    for path in "$skill/SKILL.md" "$skill/engine/scripts/run.sh" engine/scripts/run.sh; do
      printf 'M 100755 inline %s\ndata 5\ntest\n' "$path"
    done
  } | git fast-import --quiet
  git archive HEAD | tar -xf -
  mkdir -p "$skill/scripts" scripts
  cp -f "$root/$skill/scripts/sync-engine.sh" "$skill/scripts/"
  cp -f "$root/scripts/prepare-release.sh" scripts/
  git -c user.name=Test -c user.email=test@example.org tag -a "$GITHUB_REF_NAME" -m release
  GITHUB_SHA=$(git rev-parse HEAD)
  export GITHUB_SHA
  printf '{"workflow_runs":[{"head_sha":"%s","status":"completed","conclusion":"success"}]}\n' \
    "$GITHUB_SHA" > "$RUNNER_TEMP/runs.json"
}

# Run the actual workflow shell steps with only the GitHub CLI replaced.
run_release() {
  local steps
  steps=$(yq -er '(.jobs.verify.steps + .jobs.release.steps)[] | select(has("run")) | .run' "$workflow") || return
  bash -euo pipefail -c "$steps"
}

assert_unpublished() {
  run grep -q '^release ' "$RUNNER_TEMP/calls"
  [ "$status" -eq 1 ]
}

@test "release: require prior Engine CI success before publishing the exact tagged bundle" {
  [ "$(yq '.on.push.tags[0]' "$workflow")" = 'v*' ]
  [ "$(yq '.jobs.release.needs' "$workflow")" = verify ]
  [ "$(yq '.jobs.release.steps[0].with.fetch-depth' "$workflow")" = 0 ]
  [ "$(yq '.jobs.verify.permissions.actions' "$workflow")" = read ]
  [ "$(yq '.jobs.release.permissions.contents' "$workflow")" = write ]
  touch "$skill/untracked"
  run run_release
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$RUNNER_TEMP/calls")" -eq 2 ]
  grep -F "api repos/example/matrix/actions/workflows/engine-ci.yml/runs?event=push&head_sha=$GITHUB_SHA&per_page=1" "$RUNNER_TEMP/calls"
  grep -F "release create v1.0.0 --verify-tag --title v1.0.0 --notes-file $RUNNER_TEMP/notes.md $RUNNER_TEMP/helm-testgrid-matrix-v1.0.0.tar.gz" "$RUNNER_TEMP/calls"
  tar -xzf "$RUNNER_TEMP/helm-testgrid-matrix-v1.0.0.tar.gz" -C "$RUNNER_TEMP"
  local bundle="$RUNNER_TEMP/helm-testgrid-matrix"
  [ "$(cat "$bundle/VERSION")" = v1.0.0 ]
  cmp "$bundle/SKILL.md" "$skill/SKILL.md"
  [ -x "$bundle/engine/scripts/run.sh" ]
  [ ! -e "$bundle/untracked" ]
  [ ! -e "$skill/VERSION" ]
  grep -Fx -- '- feat: old' "$RUNNER_TEMP/notes.md"
}

@test "release: group conventional subjects since the prior stable tag" {
  git tag v0.9.0 HEAD~4
  git tag v1.0.0-rc.1 HEAD~1
  git tag unrelated HEAD~2
  run run_release
  [ "$status" -eq 0 ]
  diff -u - "$RUNNER_TEMP/notes.md" <<'NOTES'
## fix

- fix: three
- fix(cli): one

## feat

- feat!: two
NOTES
}

@test "release: missing, stale, pending, failed or unreadable CI evidence blocks publication" {
  for response in '{"workflow_runs":[]}' 'invalid' '' \
      '{"workflow_runs":[{"head_sha":"other","status":"completed","conclusion":"success"}]}' \
      "{\"workflow_runs\":[{\"head_sha\":\"$GITHUB_SHA\",\"status\":\"queued\",\"conclusion\":null}]}" \
      "{\"workflow_runs\":[{\"head_sha\":\"$GITHUB_SHA\",\"status\":\"completed\",\"conclusion\":\"failure\"}]}"; do
    echo "$response" > "$RUNNER_TEMP/runs.json"
    run run_release
    [ "$status" -eq 1 ]
    [[ "$output" == *"Engine CI must pass"* ]]
    [ ! -e "$RUNNER_TEMP/notes.md" ]
    assert_unpublished
  done
}

@test "release: a green SHA must match the checkout" {
  export GITHUB_SHA=0123456789012345678901234567890123456789
  printf '{"workflow_runs":[{"head_sha":"%s","status":"completed","conclusion":"success"}]}\n' \
    "$GITHUB_SHA" > "$RUNNER_TEMP/runs.json"
  run run_release
  [ "$status" -eq 1 ]
  [[ "$output" != *"Engine CI must pass"* ]]
  [ ! -e "$RUNNER_TEMP/notes.md" ]
  assert_unpublished
}

@test "release: reject invalid tags and tags on another commit" {
  git tag v0.1.0 HEAD~1
  git tag v1.0.0-rc
  for tag in v0.1.0 v1.0.0-rc; do
    export GITHUB_REF_NAME="$tag"
    run run_release
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not point"* || "$output" == *"Expected a release tag"* ]]
    [ ! -e "$RUNNER_TEMP/helm-testgrid-matrix-$tag.tar.gz" ]
    assert_unpublished
  done
}

@test "release: bundle drift prevents both packaging and publication" {
  echo drift >> engine/scripts/run.sh
  run run_release
  [ "$status" -ne 0 ]
  [[ "$output" == *"out of sync"* ]]
  [ ! -e "$RUNNER_TEMP/helm-testgrid-matrix-v1.0.0.tar.gz" ]
  assert_unpublished
}
