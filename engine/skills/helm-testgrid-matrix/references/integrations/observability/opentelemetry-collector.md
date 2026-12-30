# opentelemetry-collector

Installs an OpenTelemetry Collector as the OTLP backend. The helm-testgrid-matrix
scenarios generated against this primer verify that the consumer chart can:

1. Send OTLP traces and metrics to a collector Service over OTLP/HTTP
2. Have the collector accept and export every item, with none refused

## What

The OpenTelemetry Collector receives telemetry, processes it and exports it.
Applications send OTLP to a Service in front of the collector: gRPC on port
4317 or HTTP on port 4318. The collector counts what it accepts, refuses and
exports in its own telemetry, served on port 8888 in Prometheus text format.

The product does not depend on a backend. Its contract is the OTLP endpoint
(commonly `OTEL_EXPORTER_OTLP_ENDPOINT`) and the signals it sends. If the
endpoint or the protocol is wrong, the application loses its telemetry and
logs a warning at most.

## When

Use this primer when the consumer chart:

- Sets `OTEL_EXPORTER_OTLP_*` environment variables or an `otlp` endpoint value
- Ships an `OpenTelemetryCollector` or `Instrumentation` object
  (`opentelemetry.io/v1alpha1`, OpenTelemetry Operator)
- Is deployed at customers that run a collector in front of their backends

## Detection signals

The chart scanner and a human reader can find the integration through:

- `kind: OpenTelemetryCollector` or `kind: Instrumentation` in `templates/`
- `apiVersion: opentelemetry.io/v1alpha1` or `v1beta1`
- Env keys `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_SERVICE_NAME`
- Values keys like `otel.endpoint`, `tracing.otlp`, `telemetry.otlp`

The scanner reports a chart through the first two signals only. The env keys
and values keys are a manual check.

## Pinned image

| Image | Version |
|-------|---------|
| `ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector` | `0.140.0` |

The core distribution has the `otlp` receiver, the `batch` processor and the
`debug` exporter. It has no shell and no `health_check` extension, so the
readiness probe is a TCP check on the OTLP/HTTP port.

## Cluster preinstall

The scenario applies one manifest (ConfigMap, Deployment, Service) in the
product namespace:

```yaml
- kind: raw_manifest
  path: chart-test/fixtures/observability/otel-collector.yaml
  namespace: sample
```

Key collector config in that manifest:

```yaml
receivers:
  otlp:
    protocols: {http: {endpoint: 0.0.0.0:4318}, grpc: {endpoint: 0.0.0.0:4317}}
processors: {batch: {timeout: 200ms}}
exporters: {debug: {verbosity: detailed}}
service:
  telemetry:
    metrics:
      readers:
        - pull: {exporter: {prometheus: {host: 0.0.0.0, port: 8888}}}
  pipelines:
    traces:  {receivers: [otlp], processors: [batch], exporters: [debug]}
    metrics: {receivers: [otlp], processors: [batch], exporters: [debug]}
```

The self-telemetry reader must bind `0.0.0.0`. The default binds `localhost`,
and the Service cannot reach it.

## What the assert proves

Scenario: `observability-otlp-export-live` (tier `live`, depth L3). Assert:
`otlp-export`, which uses `kubectl proxy` and `curl` and creates no objects.

1. It reads the collector counters (accepted, refused, exporter sent) for
   spans and metric points.
2. It posts three spans to `/v1/traces` and three metric points to
   `/v1/metrics` as OTLP/JSON, with a unique `service.name` for the run. Each
   post must return HTTP 200 and no rejected items.
3. It polls the counters until the accepted and the sent counts rise by at
   least three per signal. The refused counts must not rise.
4. With `log_deployment`, the debug exporter must print the unique
   `service.name`. This proves the content, not only the counts.

The sample chart exports no telemetry, so the scenario uses the collector as
the backend and the assert as the sender. It does not prove that the product
itself sends OTLP. For a product that does, point its endpoint value at
`http://otel-collector:4318` and keep the same assert.

## Gotchas

- **Self-telemetry bind** -> the default `localhost` binding hides port 8888
  from the Service. Set `host: 0.0.0.0`.
- **Counter names** -> a counter can carry the suffix `_total`. The assert
  reads both forms.
- **Missing pipeline** -> an OTLP/HTTP receiver with no pipeline for a signal
  answers 404 on `/v1/<signal>`. The assert fails with that code.
- **Batch delay** -> the exporter counter rises after the batch timeout. The
  assert polls up to `timeout` seconds (default 60).
- **Shared collector** -> without `log_deployment`, other senders can raise
  the counters. Use the log check on a collector that other traffic reaches.

## References

- [OpenTelemetry Collector](https://opentelemetry.io/docs/collector/)
- [OTLP/HTTP specification](https://opentelemetry.io/docs/specs/otlp/#otlphttp)
- [Collector internal telemetry](https://opentelemetry.io/docs/collector/internal-telemetry/)
- [debug exporter](https://github.com/open-telemetry/opentelemetry-collector/tree/main/exporter/debugexporter)
