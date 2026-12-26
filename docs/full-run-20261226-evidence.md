# Full-suite evidence run full-20261226

This document records one full test run of the sample chart. It follows `o0g17-sealed-suite-evidence.md`.

## Run identity

| Field | Value |
|---|---|
| run_id | `full-20261226` |
| suite | `all` |
| concurrency | 1 (sequential, one dispatcher) |
| cluster provider | kind, node image `kindest/node:v1.36.1` |
| chart under test | `sample-product` 0.1.0 (`examples/sample-product-chart`) |
| launched | 2026-12-26T17:18:11Z (from `run-meta.yaml`) |
| completed | 2026-12-26T19:45:26Z (from `result.yaml`) |
| started from | main at `0e23efcb` |

Command: `SUITE=all bash engine/scripts/dispatch-swarm.sh examples/sample-product-chart all 1 full-20261226 --run`

## Result

130 scenarios: 126 PASS, 4 FAIL, 0 SKIP. The run is one sequential pass. It was not repeated.

## Failing scenarios

- `rbac-effective-boundary`
- `scheduling-disruption-annotations`
- `networking-metallb-loadbalancer`
- `storage-local-path-snapshot`

Cause triage: see the triage report/bead. This document gives no cause.

## Committed artifacts

- `examples/sample-product-chart/chart-test/reports/full-20261226/result.yaml`: totals and status of each scenario
- `examples/sample-product-chart/chart-test/reports/full-20261226/run-meta.yaml`: run identity
- this document
