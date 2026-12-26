#!/usr/bin/env bash
# Run from the tagged checkout. Write release files only to the output directory.
set -euo pipefail

tag="${1:?usage: prepare-release.sh vX.Y.Z output-directory}"
out="${2:?missing output directory}"
version='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if ! [[ "$tag" =~ $version ]]; then
  echo "Expected a release tag of the form vX.Y.Z" >&2
  exit 1
fi
if [[ "$(git rev-parse --verify "refs/tags/$tag^{commit}")" != "$(git rev-parse HEAD)" ]]; then
  echo "Tag $tag does not point to the checked-out commit" >&2
  exit 1
fi

skill=helm-testgrid-matrix
bash "engine/skills/$skill/scripts/sync-engine.sh" --check
mkdir -p "$out"

# Select the highest lower stable version in this commit's history.
# A first release includes all reachable commits.
tags=$(git tag --merged HEAD --sort=-version:refname --list 'v*')
range=HEAD
after_current=false
while IFS= read -r candidate; do
  if [[ "$candidate" == "$tag" ]]; then
    after_current=true
  elif [[ "$after_current" == true && "$candidate" =~ $version ]]; then
    range="refs/tags/$candidate..HEAD"
    break
  fi
done <<< "$tags"

git log --format='%s' "$range" -- | awk '
  /^[a-z][a-z0-9-]*(\([^)]+\))?!?: [^[:space:]]/ {
    type = $0
    sub(/[(!:].*/, "", type)
    if (!(type in notes)) order[++n] = type
    notes[type] = notes[type] "- " $0 "\n"
  }
  END {
    if (!n) print "No Conventional Commits in this release."
    for (i = 1; i <= n; i++) {
      type = order[i]
      if (i > 1) print ""
      printf "## %s\n\n%s", type, notes[type]
    }
  }
' > "$out/notes.md"

# Include only tracked files from the tag and the generated version stamp.
printf '%s\n' "$tag" > "$out/VERSION"
git archive --prefix="$skill/" --add-file="$out/VERSION" \
  --output="$out/$skill-$tag.tar.gz" "HEAD:engine/skills/$skill"
