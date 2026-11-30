# BYO Chart Check Example

This directory demonstrates the BYO (bring-your-own) chart check workflow. It runs the sample product chart with custom values and verifies expected behavior through executable test scripts.

## Files

- `values-ci.yaml`: chart overrides (sets `replicaCount: 2`)
- `success.yaml`: test manifest listing the scripts to run
- `scripts/http-root.sh`: port-forwards the Service and verifies HTTP 200 with nginx welcome text
- `scripts/replicas-ready.sh`: waits for rollout completion and verifies 2 available replicas

## How to run

```bash
helm-testgrid-matrix check ../sample-product-chart/chart \
  -f values-ci.yaml \
  --success success.yaml
```

## What each test proves

- **http_root**: the chart renders a working ClusterIP Service that routes to nginx pods serving HTTP 200 on `/`
- **replicas_ready**: the values override (`replicaCount: 2`) was applied and both replicas are available
