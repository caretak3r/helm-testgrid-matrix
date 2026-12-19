#!/usr/bin/env bash
# Run the same pre-cluster gate as the CLI. Keep the caller's working directory
# so project discovery and relative values paths work from a consumer project.
set -euo pipefail
engine="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec uv run --quiet --project "$engine/testgrid" helm-testgrid-matrix scan-policies "$@"
