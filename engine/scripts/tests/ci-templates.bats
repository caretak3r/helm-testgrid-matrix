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

@test "ci templates: optional Docker Hub login is guarded and runs before the swarm step" {
  for f in "$ENGINE_DIR"/templates/ci/github-*.yml; do
    # yq prints the step index of each name; the login must exist and come first.
    login="$(yq '.jobs.swarm.steps | to_entries | .[] | select(.value.name == "Log in to Docker Hub (optional)") | .key' "$f")"
    run_idx="$(yq '.jobs.swarm.steps | to_entries | .[] | select(.value.name == "Run swarm*") | .key' "$f")"
    [ -n "$login" ] || { echo "$f: no Docker Hub login step" >&2; return 1; }
    [ "$login" -lt "$run_idx" ] || { echo "$f: login step is not before the swarm step" >&2; return 1; }
    guard="$(yq ".jobs.swarm.steps[$login].if" "$f")"
    [ "$guard" = "env.DOCKERHUB_USERNAME != '' && env.DOCKERHUB_TOKEN != ''" ] \
      || { echo "$f: login step guard is '$guard'" >&2; return 1; }
    [ "$(yq '.jobs.swarm.env.DOCKERHUB_TOKEN' "$f")" = '${{ secrets.DOCKERHUB_TOKEN }}' ] \
      || { echo "$f: DOCKERHUB_TOKEN is not mapped from secrets" >&2; return 1; }
  done
}
