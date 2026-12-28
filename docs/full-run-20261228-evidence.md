# Full-suite evidence run full-20261228

This document records one full test run of the sample chart. It follows `full-run-20261226-evidence.md`.

## Run identity

| Field | Value |
|---|---|
| run_id | `full-20261228` |
| suite | `all` |
| concurrency | 1 (sequential, one dispatcher) |
| cluster provider | kind, node image `kindest/node:v1.36.1` |
| chart under test | `sample-product` 0.1.0 (`examples/sample-product-chart`) |
| launched | 2026-12-28T19:02:21Z (from `run-meta.yaml`) |
| completed | 2026-12-28T21:20:26Z (from `result.yaml`) |
| started from | main at `d3f3d740` |

Command: `SUITE=all bash engine/scripts/dispatch-swarm.sh examples/sample-product-chart all 1 full-20261228 --run`

## Result

130 scenarios: 130 PASS, 0 FAIL, 0 SKIP. The run is one sequential pass. It was not repeated.

## Change since full-20261226

The run `full-20261226` had 126 PASS and 4 FAIL. These four scenarios now PASS in `result.yaml`:

- `rbac-effective-boundary` (#182)
- `scheduling-disruption-annotations` (#183)
- `storage-local-path-snapshot` (#184)
- `networking-metallb-loadbalancer` (#185)

This document gives no cause analysis beyond the pull request numbers.

## Privacy

Since #188, the `dir` field in `run-meta.yaml` is a project-relative path. The artifacts of each scenario stay unpublished. They hold local paths.

## Committed artifacts

- `examples/sample-product-chart/chart-test/reports/full-20261228/result.yaml`: totals and status of each scenario
- `examples/sample-product-chart/chart-test/reports/full-20261228/run-meta.yaml`: run identity
- this document
