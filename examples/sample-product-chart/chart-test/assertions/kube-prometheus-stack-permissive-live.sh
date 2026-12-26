#!/usr/bin/env bash
# Runs kube-prometheus-stack-live.sh in selector mode "permissive".
set -euo pipefail
export KPS_SELECTOR_MODE=permissive
exec bash "$(dirname "${BASH_SOURCE[0]}")/kube-prometheus-stack-live.sh"
