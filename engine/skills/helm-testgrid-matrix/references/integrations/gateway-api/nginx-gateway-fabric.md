# NGINX Gateway Fabric

Installs NGINX Gateway Fabric (NGF) as a Gateway API implementation. NGF uses
NGINX as the data plane. The helm-testgrid-matrix scenario for this primer
verifies that the consumer chart can:

1. Ship an HTTPRoute (and, when values ask, a Gateway) that NGF accepts.
2. Get a programmed Gateway with a data-plane Service that NGF provisions.
3. Receive an HTTP request through the NGF data plane and return the exact
   status and body of the product for the route host and path.
4. Make sure that NGF returns 404 for a host that no route matches.

## What

NGF is a control plane (`nginx-gateway` Deployment) that watches Gateway API
resources. For each Gateway with `gatewayClassName: nginx`, NGF provisions a
data-plane Deployment and Service in the namespace of the Gateway.

| Item | Value |
|---|---|
| Chart | `oci://ghcr.io/nginx/charts/nginx-gateway-fabric` |
| Chart version (pinned) | `2.9.2` (appVersion `2.9.2`, `kubeVersion >=1.32`) |
| Gateway API CRDs (required) | `v1.7.0`, standard channel |
| GatewayClass | `nginx` |
| controllerName | `gateway.nginx.org/nginx-gateway-controller` |
| Data-plane objects | Deployment + Service `<gateway>-nginx`, label `gateway.networking.k8s.io/gateway-name=<gateway>` |
| Product chart | `examples/sample-product-chart/integration-charts/nginx-gateway-fabric/` |

## When

### Detection signals

Use this primer when the consumer chart or the customer cluster shows one of
these signals:

- The chart renders `gateway.networking.k8s.io` `HTTPRoute` or `Gateway`
  objects with `gatewayClassName: nginx`.
- The chart values have a parentRef to a Gateway that NGF owns.
- The cluster has CRDs in the `gateway.nginx.org` group (`NginxProxy`,
  `NginxGateway`, `ClientSettingsPolicy`, `ObservabilityPolicy`,
  `SnippetsFilter`, `UpstreamSettingsPolicy`).
- The cluster has a GatewayClass with controllerName
  `gateway.nginx.org/nginx-gateway-controller`.
- The cluster has a Deployment named `*-nginx-gateway-fabric` (usually in the
  `nginx-gateway` namespace).

**Do not use** this primer for the NGINX Ingress Controller
(`networking.k8s.io/v1` Ingress with `ingressClassName: nginx`). That is a
different product. Use the `ingress-controllers/` primers.

## How

### Consumer chart wiring

The reference product chart has a `gateway` value block:

```yaml
gateway:
  enabled: true           # render the HTTPRoute
  create: true            # also render a Gateway owned by the release
  className: nginx
  hostname: catalog.ngf.example.test
  routedBy: nginx-gateway-fabric
  parentRef:
    name: ""              # required when create=false
    namespace: ""
    sectionName: http
  infrastructure:
    labels:
      app.kubernetes.io/part-of: catalog-api
```

- When `create: false`, the chart attaches its HTTPRoute to an existing
  Gateway through `parentRef.name`. The template fails if the name is empty.
- The HTTPRoute uses a `RequestHeaderModifier` filter that sets
  `X-Routed-By`. The product echoes this header in its body. Thus the body
  proves that the request went through the gateway, not directly to the
  Service.
- `infrastructure.labels` go to `Gateway.spec.infrastructure`. NGF copies
  them to the data-plane Deployment and Service.

### Scenario

`examples/sample-product-chart/chart-test/scenarios/gateway-api/gateway-api-nginx-gateway-fabric-live.yaml`

1. Preinstall the Gateway API CRDs v1.7.0 (`raw_manifest`).
2. Preinstall NGF 2.9.2 (`helm`) with
   `chart-test/fixtures/gateway-api/nginx-gateway-fabric-values.yaml`.
3. Install the product chart with
   `chart-test/fixtures/gateway-api/nginx-gateway-fabric-product-values.yaml`.
4. Run the asserts: `helm-status-deployed` for both releases, `pods-ready`
   for the NGF control plane and the product, and the smoke-script
   `chart-test/assertions/nginx-gateway-fabric-live.sh`.

### What the probe proves (L3)

The probe `nginx-gateway-fabric-live.sh` does these steps. Each step must
pass. A failed step is FAIL, never SKIP.

1. The CRDs `gatewayclasses`, `gateways` and `httproutes` exist and have
   `gateway.networking.k8s.io/bundle-version: v1.7.0`. If a CRD is missing,
   the probe fails before it sends a request.
2. GatewayClass `nginx` has the NGF controllerName and `Accepted=True`.
3. Exactly one HTTPRoute of the release has the expected hostname and path.
   Its Gateway has class `nginx`, `Programmed=True`, and all listeners
   `Programmed=True`. NGF (not a different controller) reports the route
   parent as `Accepted=True` and `ResolvedRefs=True`.
4. Exactly one data-plane Service exists for the Gateway. It has a ClusterIP,
   port 80, and the infrastructure label.
5. An in-cluster curl pod sends `Host: catalog.ngf.example.test` to
   `<data-plane ClusterIP>:80/api/items`. The response must be HTTP 200 with
   the exact body `catalog-api ngf-l3-proof routed-by=nginx-gateway-fabric`.
6. A second request with a random non-matching host must return 404. The body
   must not contain the product body.

The probe creates only curl pods with unique names
(`ngf-probe-<8hex>-<label>-<seq>`) and deletes each of them. It writes
evidence to `$ARTIFACTS_DIR/nginx-gateway-fabric/`: GatewayClass, Gateway,
HTTPRoute and Service JSON, plus `response-match.txt` and
`response-nomatch.txt`.

## Cluster preinstall

```yaml
preinstall:
  - kind: raw_manifest
    path: https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
  - kind: helm
    chart: oci://ghcr.io/nginx/charts/nginx-gateway-fabric
    version: "2.9.2"
    release: ngf
    namespace: nginx-gateway
    values: chart-test/fixtures/gateway-api/nginx-gateway-fabric-values.yaml
    wait: helm-deployed
    wait_timeout: 5m
```

NGF values for kind:

```yaml
nginx:
  service:
    type: ClusterIP
nginxGateway:
  gatewayClassName: nginx
  gatewayControllerName: gateway.nginx.org/nginx-gateway-controller
  productTelemetry:
    enable: false
  labels:
    helm-testgrid-matrix/role: ngf-control-plane
```

## Variants

| Variant | File | Key behavior |
|---|---|---|
| live | `gateway-api-nginx-gateway-fabric-live.yaml` | Chart-owned Gateway + HTTPRoute; exact 200 body through NGF; 404 for other host |

## Assertions

| Type | Purpose |
|---|---|
| `helm-status-deployed` | NGF release `ngf` and product release `sample` are deployed |
| `pods-ready` | NGF control plane (selector `helm-testgrid-matrix/role=ngf-control-plane`) and product pods are Ready |
| `smoke-script` | L3 routing proof through the NGF data plane |

## Known gotchas

- **CRD version pin.** The NGF chart `crds/` folder holds only the
  `gateway.nginx.org` CRDs. You must install the Gateway API CRDs first. NGF
  2.9.2 needs Gateway API v1.7.0. An older bundle can make the controller
  fail or ignore resources. The probe reads the `bundle-version` annotation
  to make sure the correct bundle is installed.
- **Use ClusterIP on kind.** `nginx.service.type` is `LoadBalancer` by
  default. On kind without MetalLB, the Service stays pending. Set it to
  `ClusterIP` and probe from inside the cluster.
- **Hook pods and `pods-ready`.** The cert-generator Job is a pre-install hook.
  Its pods have the same `app.kubernetes.io/instance` label as the control
  plane. A `pods-ready` assert with the default selector can see Completed
  Job pods. Put a custom label on the control plane with
  `nginxGateway.labels` and use it as the selector.
- **Data plane is in the Gateway namespace.** NGF creates the data-plane
  Deployment and Service `<gateway>-nginx` in the namespace of the Gateway,
  not in `nginx-gateway`. Find the Service with the label
  `gateway.networking.k8s.io/gateway-name=<gateway>`.
- **Data-plane warm-up.** The Gateway can be `Programmed=True` before NGINX
  serves the route. The first requests can fail to connect (`000`). Retry the
  match request (the probe retries up to 10 times).
- **Host header is required.** NGF matches on the route `hostnames`. A request
  without the correct `Host` header gets the NGF default 404 page.
- **Telemetry.** Set `nginxGateway.productTelemetry.enable: false`. This
  stops outbound telemetry calls from test clusters.
- **kubeVersion.** The NGF 2.9.2 chart requires Kubernetes 1.32 or later.
  Older kind node images fail at `helm install`.

## References

- [NGINX Gateway Fabric docs](https://docs.nginx.com/nginx-gateway-fabric/)
- [NGF Helm chart source](https://github.com/nginx/nginx-gateway-fabric/tree/main/charts/nginx-gateway-fabric)
- [Gateway API v1.7.0 release](https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0)
- [Gateway API specification](https://gateway-api.sigs.k8s.io/)
