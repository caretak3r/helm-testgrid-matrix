#!/usr/bin/env bash
set -euo pipefail

# replicas-ready.sh: wait for the main Deployment to be ready,
# then verify .status.availableReplicas matches the expected count.

DEPLOYMENT_NAME="$RELEASE"
EXPECTED_REPLICAS=2

echo "Waiting for Deployment $DEPLOYMENT_NAME to be ready (timeout 60s)..."
if ! kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" rollout status deployment/"$DEPLOYMENT_NAME" --timeout=60s; then
  echo "ERROR: Deployment $DEPLOYMENT_NAME did not become ready"
  exit 1
fi

# Check availableReplicas
available=$(kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" get deployment "$DEPLOYMENT_NAME" -o jsonpath='{.status.availableReplicas}')

if [[ "$available" != "$EXPECTED_REPLICAS" ]]; then
  echo "ERROR: expected $EXPECTED_REPLICAS available replicas, got: $available"
  exit 1
fi

echo "PASS: $available replicas available"
