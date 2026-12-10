#!/usr/bin/env bash
# Shared library: strip Secret payloads from captured manifests (SEC-01).
# Source this from run-scenario.sh and from bats tests — no side effects.
#
# Functions:
#   redact_secret_manifest        → stdin/stdout filter (see below)
#
# Dependencies:
#   yq v4 (mikefarah)

# redact_secret_manifest — stdin: `kubectl get secrets -o yaml` (v1/List);
# stdout: same document with every item's data, stringData, and
# last-applied-configuration annotation removed. Non-zero on unparsable input.
redact_secret_manifest() {
  yq '
    del(.items[].data) |
    del(.items[].stringData) |
    del(.items[].metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])
  ' -
}
