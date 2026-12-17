#!/usr/bin/env bats
# ci-templates.bats — the consumer CI surfaces must pin things that exist:
#   - every ENGINE_REF is the documented placeholder, a release tag of this
#     repo, or a full commit SHA present in this repo (never a phantom
#     version, never a moving branch);
#   - every kind download matches defaults/versions.yaml cli_tools.kind.
# Surfaces: engine/templates/ci/*.yml and the workflow in docs/byo-chart-check.md.

setup() {
  # BATS_TEST_FILENAME = <root>/engine/scripts/tests/ci-templates.bats
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  ENGINE_DIR="$(cd "$TESTS_DIR/../.." && pwd)"
  ROOT_DIR="$(cd "$ENGINE_DIR/.." && pwd)"
  SURFACES=(
    "$ENGINE_DIR/templates/ci/github-pr.yml"
    "$ENGINE_DIR/templates/ci/github-nightly.yml"
    "$ROOT_DIR/docs/byo-chart-check.md"
  )
  # Allowed until the first release ships (chart-test-swarm-ayf.1): it fails
  # actions/checkout with an actionable string instead of a phantom tag.
  PLACEHOLDER=REPLACE_WITH_ENGINE_COMMIT_SHA
}

@test "ci surfaces: ENGINE_REF is the placeholder, a tag, or a full commit SHA in this repo" {
  for f in "${SURFACES[@]}"; do
    [ -f "$f" ] || { echo "missing CI surface: $f" >&2; return 1; }
    refs="$(sed -nE 's/^[[:space:]]*ENGINE_REF:[[:space:]]*([^[:space:]#]+).*/\1/p' "$f")"
    [ -n "$refs" ] || { echo "$f: no ENGINE_REF line" >&2; return 1; }
    while IFS= read -r ref; do
      [ "$ref" = "$PLACEHOLDER" ] && continue
      # shortcut: resolves against local objects, so a shallow clone needs the
      # pinned tag/commit fetched; widen when a release tag is pinned here.
      if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
        git -C "$ROOT_DIR" cat-file -e "$ref^{commit}" 2>/dev/null \
          || { echo "$f: ENGINE_REF $ref is not a commit in this repo" >&2; return 1; }
      else
        git -C "$ROOT_DIR" rev-parse --verify --quiet "refs/tags/$ref^{commit}" >/dev/null \
          || { echo "$f: ENGINE_REF '$ref' is neither a tag of this repo nor a full commit SHA" >&2; return 1; }
      fi
    done <<< "$refs"
  done
}

@test "ci surfaces: kind download matches defaults/versions.yaml cli_tools.kind" {
  want="$(yq '.cli_tools.kind' "$ENGINE_DIR/defaults/versions.yaml")"
  [[ "$want" == *.*.* ]] || want="$want.0"  # "0.27" -> kind release v0.27.0
  for f in "${SURFACES[@]}"; do
    [ -f "$f" ] || { echo "missing CI surface: $f" >&2; return 1; }
    got="$(grep -oE 'kind\.sigs\.k8s\.io/dl/v[^/]+/' "$f" | sed -E 's#.*/dl/v([^/]+)/#\1#')"
    [ -n "$got" ] || { echo "$f: no kind download URL" >&2; return 1; }
    while IFS= read -r v; do
      [ "$v" = "$want" ] || { echo "$f: kind v$v, engine pins v$want (cli_tools.kind)" >&2; return 1; }
    done <<< "$got"
  done
}

@test "ci templates: Docker Hub secrets reach only the login step, which is a no-op without them" {
  for f in "$ENGINE_DIR"/templates/ci/github-*.yml; do
    login="$(yq '.jobs.swarm.steps | to_entries | .[] | select(.value.name == "Log in to Docker Hub (optional)") | .key' "$f")"
    run_idx="$(yq '.jobs.swarm.steps | to_entries | .[] | select(.value.name == "Run swarm*") | .key' "$f")"
    [ -n "$login" ] || { echo "$f: no Docker Hub login step" >&2; return 1; }
    [ "$login" -lt "$run_idx" ] || { echo "$f: login step is not before the swarm step" >&2; return 1; }
    [ "$(yq ".jobs.swarm.env | has(\"DOCKERHUB_TOKEN\") or has(\"DOCKERHUB_USERNAME\")" "$f")" = false ] \
      || { echo "$f: Docker Hub secrets are in the job env" >&2; return 1; }
    [ "$(yq ".jobs.swarm.steps[$login].env.DOCKERHUB_TOKEN" "$f")" = '${{ secrets.DOCKERHUB_TOKEN }}' ] \
      || { echo "$f: login step env lacks DOCKERHUB_TOKEN" >&2; return 1; }
    [ "$(yq ".jobs.swarm.steps[$login].env.DOCKERHUB_USERNAME" "$f")" = '${{ secrets.DOCKERHUB_USERNAME }}' ] \
      || { echo "$f: login step env lacks DOCKERHUB_USERNAME" >&2; return 1; }
    [ "$(yq ".jobs.swarm.steps[$login] | has(\"if\")" "$f")" = false ] \
      || { echo "$f: login step must guard in the shell, not with if" >&2; return 1; }

    # Run the step's script with a stub docker that logs its calls.
    yq ".jobs.swarm.steps[$login].run" "$f" > "$BATS_TEST_TMPDIR/login.sh"
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/sh\necho "$@" >> "%s/docker.calls"\ncat >/dev/null\nexit 1\n' \
      "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/bin/docker"
    chmod +x "$BATS_TEST_TMPDIR/bin/docker"
    rm -f "$BATS_TEST_TMPDIR/docker.calls"

    for empty in "u:" ":t" ":"; do   # any missing credential skips the login
      PATH="$BATS_TEST_TMPDIR/bin:$PATH" DOCKERHUB_USERNAME="${empty%%:*}" DOCKERHUB_TOKEN="${empty#*:}" \
        run bash -e "$BATS_TEST_TMPDIR/login.sh"
      [ "$status" -eq 0 ] || { echo "$f: empty credentials ($empty) exit $status" >&2; return 1; }
      [[ "$output" == *"No Docker Hub credentials are set. The job continues without a login."* ]]
      [ ! -e "$BATS_TEST_TMPDIR/docker.calls" ] || { echo "$f: docker called without credentials" >&2; return 1; }
    done

    PATH="$BATS_TEST_TMPDIR/bin:$PATH" DOCKERHUB_USERNAME=u DOCKERHUB_TOKEN=secret-t \
      run bash -e "$BATS_TEST_TMPDIR/login.sh"
    grep -qx 'login -u u --password-stdin' "$BATS_TEST_TMPDIR/docker.calls" \
      || { echo "$f: docker login not called as expected" >&2; return 1; }
    [[ "$output" != *secret-t* ]]
  done
}
