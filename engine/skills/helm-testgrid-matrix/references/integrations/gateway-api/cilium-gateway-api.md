# Cilium Gateway API

Uses Cilium as the Gateway API implementation. Cilium is the CNI and the
Gateway controller at the same time. The data plane is the Cilium Envoy proxy
on the node, so no extra proxy Deployment exists. The helm-testgrid-matrix
scenario for this primer verifies that the consumer chart can:

1. Ship an HTTPRoute (and, when values ask, a Gateway) that Cilium accepts.
2. Get a Programmed Gateway with an address from Cilium LB-IPAM.
3. Receive an HTTP request through the Cilium data plane and return the exact
   status and body of the product for the route host and path.
4. Make sure that Cilium returns 404 for a host that no route matches.

## What

| Item | Value |
|---|---|
| Chart | `cilium/cilium`, version from the project `chart-test/versions.yaml` (`cni.cilium.version`, now `1.19.4` in `examples/sample-product-chart/chart-test/versions.yaml`) |
| Gateway API CRDs (required) | `v1.4.1`, standard channel: GatewayClass, Gateway, HTTPRoute, GRPCRoute, ReferenceGrant |
| GatewayClass | `cilium` (created by the Cilium helm release) |
| controllerName | `io.cilium/gateway-controller` |
| Data-plane objects | Service `cilium-gateway-<gateway>` (type LoadBalancer), label `gateway.networking.k8s.io/gateway-name=<gateway>` |
| Cilium values | `gatewayAPI.enabled=true`, `kubeProxyReplacement=true` |
| Product chart | `examples/sample-product-chart/integration-charts/nginx-gateway-fabric/` (the chart renders a plain Gateway and HTTPRoute; `gateway.className` selects the class) |

## When

### Detection signals

- The chart renders `gateway.networking.k8s.io` `Gateway` or `HTTPRoute`
  objects with `gatewayClassName: cilium`.
- The cluster has a GatewayClass with controllerName
  `io.cilium/gateway-controller`.
- The cluster runs Cilium with `gatewayAPI.enabled=true` (see the
  `cilium-config` ConfigMap, key `enable-gateway-api`).

**Do not use** this primer for Cilium Ingress (`ingressClassName: cilium`).
Use `cni/cilium.md` for that. Do not use it when Cilium is only the CNI and
another controller (Envoy Gateway, Contour, NGF) owns the Gateway.

## How

### Consumer chart wiring

```yaml
gateway:
  enabled: true
  create: true
  className: cilium
  hostname: catalog.cilium.example.test
  routedBy: cilium-gateway-api
```

### Scenario

`examples/sample-product-chart/chart-test/scenarios/gateway-api/gateway-api-cilium-gateway-api-basic.yaml`

- `cluster.config`: `fixtures/cni/kind-cilium.yaml` (default CNI off, kube-proxy off).
- `cluster.cni`: provider `cilium`, `kube_proxy_replacement: true`, values
  `fixtures/gateway-api/cilium-gateway-api-cilium-values.yaml`.
- `cluster.cni.pre_manifests`: the Gateway API `v1.4.1` `standard-install.yaml`.
  The engine applies it before the Cilium install (see Cluster preinstall).
- `cluster.preinstall`: a `CiliumLoadBalancerIPPool` (`198.51.100.240/28`).
- Tag `nightly`. The scenario is not in the curated live set.

### What the probe proves (L3)

`chart-test/assertions/cilium-gateway-api-basic.sh` prints `ASSERTION_DEPTH: L3`
and checks, in this order:

1. All required Gateway API CRDs exist, carry `bundle-version` `v1.4.1`, and
   were created before the first `cilium-operator` pod started.
2. GatewayClass `cilium` is Accepted, has controllerName
   `io.cilium/gateway-controller`, and belongs to the `cilium` helm release.
3. The Gateway is Programmed (also each listener), has an IPv4 address, and the
   HTTPRoute is Accepted and ResolvedRefs for the Cilium controller.
4. The Gateway Service is `LoadBalancer` and its ingress IP equals the Gateway address.
5. A pod in the cluster sends `Host: catalog.cilium.example.test` to the
   Gateway address and gets status 200 with the exact product body.
6. A request with a host that no route matches gets 404 and not the product body.

A missing CRD, a missing GatewayClass, or a Gateway that is not Programmed is a
FAIL. It is never a SKIP.

## Cluster preinstall

Order matters. Cilium starts its Gateway controller only when the CRDs exist at
operator start. If the CRDs are missing, the operator keeps Gateway API off
and no GatewayClass exists. A later CRD install needs an operator restart.

1. kind cluster with the default CNI off and kube-proxy off.
2. `cluster.cni.pre_manifests`: `cluster-up.sh` applies each URL with
   `kubectl apply --server-side` before the Cilium helm install. The apply
   works while nodes are NotReady.
3. Cilium helm install with `gatewayAPI.enabled=true`.
4. `cluster.preinstall` applies the LB-IPAM pool.
5. The product chart is installed.

`cluster.cni.pre_manifests` accepts `https://` URLs only. A scenario with another
scheme fails in `run-scenario.sh`.

## Variants

| Variant | Status |
|---|---|
| LoadBalancer mode with LB-IPAM pool (this scenario) | live |
| Host network mode (`gatewayAPI.hostNetwork.enabled=true`) | not used, see gotchas |
| TLSRoute, GRPCRoute traffic | not tested |

## Assertions

| Assertion | Purpose |
|---|---|
| `helm-status-deployed` | The product release is deployed |
| `pods-ready` in `kube-system`, `io.cilium/app=operator` | The Cilium operator runs |
| `pods-ready` in `sample` | The product pods are Ready |
| `smoke-script` `cilium-gateway-api-basic.sh` | L3 probe above |

## Known gotchas

- **CRDs first.** Cilium needs the Gateway API CRDs before the operator
  starts. Apply them with `cluster.cni.pre_manifests`. `cluster.preinstall`
  runs after the CNI and is too late.
- **CRD version.** Cilium 1.19 documents Gateway API `v1.4.1`. NGF 2.9 needs
  `v1.7.0`. Do not run both in one cluster.
- **kubeProxyReplacement.** Cilium Gateway API needs
  `kubeProxyReplacement=true`. `l7Proxy` must stay on (default).
- **No address, no Programmed.** Cilium sets Programmed=True only when the
  Gateway Service has a LoadBalancer ingress. kind has no cloud load balancer,
  so the Gateway stays `AddressNotAssigned` without an LB-IPAM pool. Host
  network mode exposes the listener on the node port, but it leaves the Gateway
  with no address, so the probe cannot prove Programmed. This scenario uses the pool.
- **Pool range.** `198.51.100.240/28` is a documentation range (TEST-NET-2). It
  is reachable only from inside the cluster, so the probe curls from a pod.
- **Gateway Service name.** Cilium names the Service `cilium-gateway-<gateway>`.
  The Gateway name comes from the product chart helper (`<release>-catalog-api`).

## References

- https://docs.cilium.io/en/v1.19/network/servicemesh/gateway-api/gateway-api/
- https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.4.1
- `references/integrations/cni/cilium.md`
- `references/integrations/gateway-api/nginx-gateway-fabric.md`
