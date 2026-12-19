#!/usr/bin/env bash
# AUTHORED ONLY. Inspect admitted Pod specs without reading any token contents.
set -euo pipefail

if ! kubectl --context "${KUBE_CONTEXT:?}" -n "${NAMESPACE:?}" get pods -l "app=${RELEASE:?}" -o json |
  jq -e '
    .items | type == "array" and length > 0 and all(.[].spec;
      . as $pod |
      .serviceAccountName == "helm-testgrid-matrix-gke-sa" and
      .hostNetwork != true and
      any(.volumes[]?;
        .name as $volume |
        any(.projected.sources[]?; .serviceAccountToken.path == "token") and
        any($pod.containers[]?; .name == "app" and
          any(.volumeMounts[]?;
            .name == $volume and .readOnly == true and .subPath == null and .subPathExpr == null and
            .mountPath == "/var/run/secrets/kubernetes.io/serviceaccount")))
    )' >/dev/null; then
  echo "FAIL: expected the linked ServiceAccount and its read-only projected token on each app Pod" >&2
  exit 1
fi
echo "ASSERTION_DEPTH: L1"
