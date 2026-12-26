# Envoy Gateway

## What

Envoy Gateway is the official Kubernetes Gateway API implementation built on
the Envoy proxy. It runs a control plane (the `gateway-helm` deployment) that
watches Gateway API resources — GatewayClass, Gateway, HTTPRoute, GRPCRoute,
TLSRoute and TCPRoute — and dynamically programs Envoy proxy instances as the data plane.
The controller is packaged as an OCI Helm chart at
`oci://docker.io/envoyproxy/gateway-helm` and manages the full lifecycle:
CRD installation, controller deployment, and Envoy proxy provisioning.

The GatewayClass name is `envoy` and its controllerName is
`gateway.envoyproxy.io/gatewayclass-controller`. Match these exactly when
creating Gateway resources — a Gateway referencing any other `gatewayClassName`
will not be reconciled by Envoy Gateway.

For helm-testgrid-matrix, Envoy Gateway is the primary Gateway API implementation
for Milestone 5. Every scenario exercises the full Gateway API flow: CRD
install, controller deploy, GatewayClass acceptance, Gateway programming, and
route admission.

## When

Use Envoy Gateway scenarios when the Helm chart under test:

- Needs to be reachable through a Gateway API HTTPRoute (HTTP traffic routed
  through the Envoy data plane).
- Exposes a gRPC service and needs a GRPCRoute to handle protocol-aware
  routing (HTTP/2, gRPC reflection).
- Routes TLS by server name and terminates TLS at the product.
- Carries a line protocol over raw TCP.
- Requires layer-7 policy enforcement via Envoy Gateway's SecurityPolicy CRD
  (CORS, JWT authentication, rate limiting).
- Terminates TLS on the Gateway listener using a cert-manager-issued
  certificate (compose scenario with M3 cert-manager).
- Needs to coexist with Gateway API CRDs and a running Gateway API controller.

**Do not use** Envoy Gateway if:

- The chart merely needs a classic Ingress controller — use traefik or
  nginx-ingress primers (Milestone 4).
- You are testing a different Gateway API implementation (istio-gateway-api
  or contour-gateway-api) — each has its own primer.

## How

### Consumer chart wiring

The sample product chart exposes a `gatewayRoute` value block. Set these
values to enable the chart's HTTPRoute template:

```yaml
gatewayRoute:
  enabled: true
  parentRef:
    name: sample-gw
    sectionName: http
```

When `gatewayRoute.enabled` is `true`, the chart creates an HTTPRoute resource
referencing the named Gateway parent. The chart does **not** create GatewayClass
or Gateway resources. The scenario applies those fixtures during preinstall
or in a smoke script.

### Scenario pattern

Use this pattern for HTTPRoute scenarios. For other protocols, use the
[protocol checks](#protocol-checks) below.

1. **Preinstall Gateway API CRDs** (raw_manifest) — applies the upstream
   `standard-install.yaml` from `kubernetes-sigs/gateway-api` to register
   GatewayClass, Gateway, HTTPRoute, GRPCRoute, and related CRDs.

2. **Preinstall Envoy Gateway controller** (helm) — installs the OCI chart
   `oci://docker.io/envoyproxy/gateway-helm` into `envoy-gateway-system`
   namespace. The chart bundles its own CRDs, but the explicit CRD preinstall
   ensures Gateway API CRDs are registered before the controller starts.

3. **Install the product chart** with `gatewayRoute.enabled: true`.

4. **Run a smoke-script** that:
   - Creates a GatewayClass named `envoy` with `controllerName:
     gateway.envoyproxy.io/gatewayclass-controller`.
   - Creates a Gateway in the product namespace.
   - Creates the route resource (HTTPRoute, GRPCRoute, etc.).
   - Waits for GatewayClass `Accepted=True`, Gateway `Programmed=True`,
     and route `Accepted=True`.
   - Probes the backend through the gateway's address or Envoy proxy pod IP.
   - Exits 0 (PASS) or non-zero (FAIL) with a diagnostic message.

## Cluster preinstall

### Gateway API CRDs (raw_manifest)

```yaml
kind: raw_manifest
path: chart-test/fixtures/gateway-api/gateway-api-crds.yaml
```

The manifest at this path must contain all standard Gateway API CRDs from
`kubernetes-sigs/gateway-api`. Reference the upstream release YAML, trimmed
to the CRD definitions only (namespace-scoped and cluster-scoped). The
`raw_manifest` preinstall applies these via `kubectl apply --server-side
--force-conflicts` (per `apply-scenario.sh` conventions).

### Envoy Gateway OCI helm chart

```yaml
kind: helm
chart: oci://docker.io/envoyproxy/gateway-helm
version: v1.1.2
release: envoy-gateway
namespace: envoy-gateway-system
values:
  config:
    envoyGateway:
      provider:
        type: Kubernetes
wait: pods-ready
wait_timeout: 5m
```

**Important:** The OCI chart path is `oci://docker.io/envoyproxy/gateway-helm`.
The older classic-repo Helm chart URL on `gateway.envoyproxy.io` is **defunct**
and must not appear in any scenario or primer. No `repo` block is needed for OCI
charts — Helm resolves them directly.

After this preinstall completes, the `gateway-helm` deployment pods must be
Ready in the `envoy-gateway-system` namespace. The controller will then begin
watching for GatewayClass resources.

### Cert-manager (cross-feature compose only)

```yaml
kind: helm
chart: jetstack/cert-manager
version: v1.14.0
release: cert-manager
namespace: cert-manager
repo:
  name: jetstack
  url: "https://charts.jetstack.io"
values:
  installCRDs: true
wait: pods-ready
wait_timeout: 3m
```

```yaml
kind: raw_manifest
path: chart-test/fixtures/certificates/selfsigned-clusterissuer.yaml
```

The cross-feature scenario (`gateway-api-envoy-gateway-cert-manager-tls`)
installs cert-manager alongside Envoy Gateway and uses a cert-manager
Certificate to provision a TLS Secret. The Gateway listener's
`tls.certificateRefs` points at this Secret.

## Variants

The sample product includes these Envoy Gateway scenarios in the Gateway API category.

| Variant | File | Key behavior |
|---|---|---|
| httproute | `gateway-api-envoy-gateway-httproute.yaml` | GatewayClass `envoy` Accepted=True; Gateway Programmed=True; HTTPRoute Accepted=True; HTTP curl returns 200 |
| grpcroute | `gateway-api-envoy-gateway-grpcroute.yaml` | gRPC reflection lists the configured application service |
| tlsroute | `gateway-api-envoy-gateway-tlsroute.yaml` | The product serves its own certificate only for the matching SNI |
| tcproute | `gateway-api-envoy-gateway-tcproute.yaml` | A TCP server returns a fresh line with the expected prefix |
| security-policy-attach | `gateway-api-envoy-gateway-security-policy-attach.yaml` | SecurityPolicy targetRef binds HTTPRoute/Gateway with Accepted=True; CORS header on preflight |
| cert-manager-tls | `gateway-api-envoy-gateway-cert-manager-tls.yaml` | Gateway listener tls.certificateRefs points to cert-manager Secret; HTTPS curl returns 200 with expected cert |
| httproute-filters | `gateway-api-envoy-gateway-httproute-filters.yaml` | An echo backend shows the headers, path and Host that reach it after RequestHeaderModifier and URLRewrite; paths outside the rule stay unchanged |
| httproute-weighted-split | `gateway-api-envoy-gateway-httproute-weighted-split.yaml` | 80/20 backendRefs split over 1000 requests; a backendRef with weight 0 gets none |
| httproute-timeout-retry | `gateway-api-envoy-gateway-httproute-timeout-retry.yaml` | Route `timeouts.request: 3s` answers 504 for an 8 s backend; a BackendTrafficPolicy retry is counted at the backend |

The httproute variant is the baseline (fastest to run). The cert-manager-tls
variant is the cross-feature compose scenario spanning M5 (gateway-api) and
M3 (certificates).

## Assertions

Use the relevant checks for the scenario.

| Type | Purpose |
|---|---|
| `helm-status-deployed` | Confirm both the envoy-gateway helm release and the product chart release are deployed |
| `pods-ready` | Confirm all pods in product, envoy-gateway-system, and (when applicable) cert-manager namespaces are Ready |
| `smoke-script` | Create Gateway API resources, wait for admission/programming, probe the backend |

The smoke-script assertions live under
`examples/sample-product-chart/chart-test/assertions/` and are referenced by
`path` from the scenario. Each script receives `RELEASE`, `NAMESPACE`,
`KUBECONFIG`, `KUBE_CONTEXT`, and `PROJECT_DIR` via the environment.

## Protocol checks

Run each nightly scenario in its own kind cluster. The fixtures reuse the same
Gateway name. The TCP and TLS scenarios apply the Gateway API v1.2.1
experimental CRDs before they install Envoy Gateway v1.3.0. They use
`v1alpha2` for TCPRoute and TLSRoute. The standard CRDs alone do not supply
those types at this version. The gRPC scenario keeps its existing v1.1.2
controller and v1 GRPCRoute.

Set `namespace`, `gateway_name`, `listener`, `route_name` and `backend_service`.
Use a single Service backend in the same namespace as the Route and Gateway.
Bind the Route to the listener with `parentRefs[].sectionName`. Set
`controller_namespace` to the namespace of the proxy Service. For Envoy,
use `envoy-gateway-system`. Each check selects the proxy by the Gateway name
and namespace and uses the listener port. No external IP is necessary.

Each check requires a current accepted GatewayClass, a programmed listener
and current `Accepted=True` and `ResolvedRefs=True` conditions for that
controller and parent. Use `retries` and `timeout` to allow for proxy startup.
A missing resource or failed client command fails the check after retries.

### GRPCRoute

Use `grpc-routes-traffic` on an HTTP listener. Enable gRPC server reflection.
Set `gateway_host` to the exact Route hostname and `expected_service` to the
fully qualified service name. The sample smoke script creates the Route.
The L3 check sends a plaintext gRPC reflection request with that authority
through the proxy and requires an exact match for `grpcbin.GRPCBin`.
Application methods need separate checks.

### TLSRoute

Use `tls-passthrough-routes-traffic` on a TLS listener with
`tls.mode: Passthrough`. Set `gateway_host` to the exact Route hostname.
The sample uses cert-manager to issue the product certificate. The Gateway
has no certificate reference. The client sends the same SNI directly to the
backend and through the proxy. Both HTTPS requests to `/` must return 200
and the same public leaf certificate. A handshake for `unmatched.invalid`
must fail on that listener. Reserve that name for the negative check.
The probe compares certificates without CA validation. It does not read a
Kubernetes Secret or prove trust in a public issuer.

### TCPRoute

Use `tcp-routes-traffic` on a dedicated TCP listener. Send traffic to an
echo Service that reads one line, prepends `response_prefix` and closes
the connection. The sample uses `echo:` on port 9000. Each attempt sends a
new token. A stale reply, a bare TCP connection or a different prefix fails
the check. The TCP and gRPC backends are test fixtures. The TLS backend is
the product Service.

## Advanced HTTPRoute features

The three `httproute-*` variants above prove one feature each with an L3
probe on a live kind cluster. They use Envoy Gateway v1.1.2. They share
`assertions/envoy-gateway-advanced-lib.sh`. A curl pod in the product
namespace sends the requests to the proxy Service.

| Feature | Gateway API field | What the probe proves | Limits |
|---|---|---|---|
| Header and rewrite filters | `RequestHeaderModifier` (set, add, remove), `URLRewrite` (`ReplacePrefixMatch`, `hostname`) | The echo backend sees the set, added and removed headers, `/api/x` as `/v2/x`, and the rewritten Host. `/other` and `/apiary` arrive unchanged | `/apiary` shows that `PathPrefix /api` matches whole path segments only |
| Weighted split | `backendRefs[].weight` | 1000 requests give a v2 count of 135 to 265 for 80/20. Weight 0 gives v2 no request | Envoy Gateway v1.1.2 balances by weighted round robin: v2 was 199 or 200 of 1000 in every run. The probe window also fits a random pick |
| Timeout | `rules[].timeouts.request` | 504 after 3 s for an 8 s backend. A 1 s backend answers 200 | The v1.1.0 standard CRD has no `timeouts` field. Use the v1.1.0 experimental install (`experimental-install.yaml`) |
| Retry | Envoy Gateway `BackendTrafficPolicy` `spec.retry` | The backend counts 1 request with no policy, 3 for two failures, 4 when every try fails (1 + `numRetries` 3) | The v1.1.0 CRDs have no HTTPRoute `retry` field. The policy targets the route with `targetRef`. The fixture fails with 500 and the policy retries on 500; 503 was not tested |

The retry count comes from the backend, not from the client status. The fixture
keeps one counter file per key and the probe reads it with `kubectl exec`.

## Known gotchas

- **GatewayClass must be named `envoy`** — The envoy-gateway controller only
  reconciles GatewayClasses whose `spec.controllerName` equals
  `gateway.envoyproxy.io/gatewayclass-controller`. The GatewayClass `metadata.name`
  should be `envoy` by convention.

- **Envoy Gateway takes up to 3m to provision the data plane** — After creating
  a Gateway, the controller provisions an Envoy Proxy deployment and service.
  Check the named listener in `status.listeners`. The top-level Gateway
  can still report `AddressNotAssigned` on kind.

- **Gateway address on kind** — Envoy Gateway creates a LoadBalancer Service
  for the Envoy proxy. On kind clusters without MetalLB, the Service external IP
  stays in `<pending>`. Use the proxy Service DNS name from a client Pod.

- **GRPCRoute requires a gRPC backend** — The chart's standard nginx pod does
  not speak gRPC. The grpcroute variant deploys a separate gRPC reflection
  server via a `raw_manifest` fixture and creates a GRPCRoute pointing at it.

- **SecurityPolicy is an Envoy Gateway CRD** — The `SecurityPolicy` resource is
  in `gateway.envoyproxy.io/v1alpha1`. It is installed by the envoy-gateway
  Helm chart (not by the Gateway API standard CRDs).

- **Old Helm chart URL is defunct** — The classic Helm chart repo on
  `gateway.envoyproxy.io` is no longer maintained. The only valid source is the
  OCI registry: `oci://docker.io/envoyproxy/gateway-helm`.

- **CRD ownership conflicts** — Both the Gateway API standard-install.yaml and
  the envoy-gateway Helm chart may define overlapping CRDs. The
  `apply-scenario.sh` script uses `--server-side --force-conflicts` to safely
  reconcile them.

- **Scope component for gRPC** — The chart's `scope` component (enabled via
  `scope.enabled: true`) can serve as a second backend for multi-route tests,
  but it is an nginx container (not gRPC). Deploy a dedicated gRPC service for
  GRPCRoute tests.

- **Envoy proxy port mapping** — The envoy data-plane container listens on port
  10080 (not 80). The LoadBalancer Service created by envoy-gateway maps Service
  port 80 → container port 10080. Always probe via the Service ClusterIP (found
  in `envoy-gateway-system` namespace with label
  `gateway.envoyproxy.io/owning-gateway-name=<gw-name>`), not via pod IP.

- **SecurityPolicy status nesting** — SecurityPolicy Accepted conditions are
  nested under `status.ancestors[0].conditions`, not at top-level
  `status.conditions`. Use jsonpath
  `{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}`.

- **Staged apply for SecurityPolicy** — Apply GatewayClass + Gateway first and
  wait for listener `Programmed=True`, then apply HTTPRoute + SecurityPolicy.
  Applying all four resources in a single `kubectl apply` may cause the envoy
  controller to skip listener status population (status updater bypass).

- **Retry probes (data-plane warm-up)** — After the Gateway listener reports
  `Programmed=True` and the HTTPRoute/GRPCRoute reports `Accepted=True`, the
  envoy data-plane may need up to 30s before it actually accepts traffic. Use
  a retry loop (e.g., 20 attempts × 6s = 2m) when probing via curl/grpcurl.

- **gRPC backend image** — Use `docker.io/moul/grpcbin:latest` which provides
  gRPC reflection on port 9000. The GCR image
  (`gcr.io/k8s-staging-gateway-api/echo-basic`) used in upstream documentation
  may not be pullable from all environments.

## References

- [Envoy Gateway documentation](https://gateway.envoyproxy.io/)
- [Envoy Gateway OCI Helm chart](https://github.com/envoyproxy/gateway/pkgs/container/gateway-helm)
- [Gateway API specification](https://gateway-api.sigs.k8s.io/)
- [Gateway API CRDs (upstream)](https://github.com/kubernetes-sigs/gateway-api/releases)
- [GRPCRoute documentation](https://gateway-api.sigs.k8s.io/guides/grpc-routing/)
- [SecurityPolicy reference](https://gateway.envoyproxy.io/docs/tasks/security/)
