# Release the Helm Testgrid Matrix skill

Only the release owner pushes a release tag. Use a new stable version of
the form `vX.Y.Z`. The examples use `v0.1.0` for the first release.

## Check the commit

1. Select a commit on `main`. Wait for its **Engine CI** push run to pass.
   A pull request run can test a different merge commit.
2. Use a clean checkout of that commit with full history and all tags.
   Run the commands below from the repository root.

   ```sh
   git fetch origin --tags
   git status --short
   git rev-parse HEAD
   bash engine/skills/helm-testgrid-matrix/scripts/sync-engine.sh --check
   ```

3. Compare the SHA with the successful run. Stop if the SHA differs, the
   checkout has changes, or the bundle check fails. Fix drift in a new
   commit and wait for Engine CI again.

## Preview and publish

Create the local tag. Preview the release notes and archive before you
push. This step does not contact GitHub.

```sh
tag=v0.1.0
git tag -a "$tag" -m "$tag" HEAD
out=$(mktemp -d)
bash scripts/prepare-release.sh "$tag" "$out"
cat "$out/notes.md"
tar -tzf "$out/helm-testgrid-matrix-$tag.tar.gz"
tar -xOzf "$out/helm-testgrid-matrix-$tag.tar.gz" helm-testgrid-matrix/VERSION
```

The notes group Conventional Commit subjects by type. The range starts
after the highest lower stable version reachable from this commit. The
first release includes all matching subjects in the history.

After review, the owner pushes only this tag.

```sh
git push origin "refs/tags/$tag"
```

The [Release workflow](.github/workflows/release.yml) checks the latest
Engine CI push run for this SHA. Missing, pending, or failed evidence
blocks publication. If CI was pending, wait for it to pass and rerun the
release workflow for the same tag.

The workflow checks the bundled engine for drift, then packages the
tracked skill files and a `VERSION` file that contains the tag. It uses the
built-in GitHub token to create the release and attach the archive.

## Verify the release

Open the GitHub Release. Check the tag, notes, and attached
`helm-testgrid-matrix-v0.1.0.tar.gz` for the selected version. Download the
archive and check its `VERSION` with the command above. Leave published tags
in place. Use a new version for a correction.

After publication, update both [consumer CI templates](engine/templates/ci/)
to pin the published tag. Sync the bundled engine and run the
[template tests](engine/scripts/tests/ci-templates.bats) in that follow-up.
