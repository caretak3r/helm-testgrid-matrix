#!/usr/bin/env bash
# Runs kube-prometheus-stack-live.sh in selector mode "strict-unlabelled".
set -euo pipefail
export KPS_SELECTOR_MODE=strict-unlabelled
exec bash "$(dirname "${BASH_SOURCE[0]}")/kube-prometheus-stack-live.sh"
