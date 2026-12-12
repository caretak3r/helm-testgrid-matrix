# F5 NGINX Ingress Controller (nginx.org)

## What

The F5 NGINX Ingress Controller (NIC) is the NGINX-maintained Ingress controller
from `github.com/nginx/kubernetes-ingress`. It is a different project from the
community `kubernetes/ingress-nginx` controller. The community controller is
retired (March 2026, repository archived). NIC is one successor path.

NIC reads standard `networking.k8s.io/v1` Ingress objects. It uses its own
annotation dialect, `nginx.org/*`. It ignores `nginx.ingress.kubernetes.io/*`
annotations without an error. NIC also serves optional CRDs (`VirtualServer`,
`VirtualServerRoute`, `TransportServer`, `Policy` in `k8s.nginx.org/v1`).

The helm-testgrid-matrix scenario for NIC proves that a product chart can:

1. Route an Ingress with `ingressClassName: nginx` through NIC.
2. Get an exact HTTP status and body from the product upstream.
3. Get the effect of one `nginx.org/*` annotation (`nginx.org/rewrites`) on the
   data plane.

## When

| Situation | Decision |
|---|---|
| Product ships a `networking.k8s.io/v1` Ingress | Run this scenario next to the legacy `nginx-ingress` lane |
| Product uses `nginx.ingress.kubernetes.io/*` annotations | NIC ignores them. Port each one to `nginx.org/*` or a NIC `Policy`, then prove the effect |
| Product ships `VirtualServer` CRs | Keep `controller.enableCustomResources: true` (default) and add a CRD scenario |
| Product needs `nginx.org/server-snippets` or `location-snippets` | Snippets are off by default (`controller.enableSnippets: false`). Do not turn them on only to get green |

## How

### Detection signals

| Signal in the product chart | Meaning |
|---|---|
| `kind: Ingress` in `templates/` | Scanner signal `ingress`. NIC is a candidate controller |
| `ingressClassName: nginx` | Matches the NIC default IngressClass name |
| `nginx.org/` annotation keys | Product targets NIC directly |
| `nginx.ingress.kubernetes.io/` annotation keys | Product targets the retired controller. NIC drops these keys |
| `k8s.nginx.org/v1` `apiVersion` | Product ships NIC CRDs (`VirtualServer`, `Policy`) |

### Integration mechanism

NIC creates the IngressClass `nginx` with `spec.controller:
nginx.org/ingress-controller`. The legacy controller uses `k8s.io/ingress-nginx`.
Both use the class name `nginx`, so the class name alone does not identify the
controller. The probe reads `spec.controller`.

When NIC accepts an Ingress, it records a `Normal` event with reason
`AddedOrUpdated` on that Ingress. When it rejects one, it records `Rejected`.

`nginx.org/rewrites: "serviceName=<svc> rewrite=/"` replaces the Ingress path
prefix with the rewrite value before NIC sends the request upstream. With path
`/shop/` and rewrite `/`, a request for `/shop/x` arrives at the upstream as `/x`.

### Reference product chart

`examples/sample-product-chart/integration-charts/f5-nginx-ingress/` is the
storefront product:

- `Deployment` + `Service` (`storefront`): NGINX returns
  `storefront uri=$request_uri` for every path, so the body shows what the
  upstream received.
- `Ingress` (only when `ingress.enabled=true`): class `ingress.className`
  (default `nginx`), host `storefront.example.test`, path `/shop/` (Prefix), and
  `nginx.org/rewrites: "serviceName=<release> rewrite=/"`.

### Probe pattern

`chart-test/assertions/f5-nginx-ingress-live.sh`:

1. IngressClass `nginx` has `spec.controller == nginx.org/ingress-controller`.
2. Controller pods are Ready. The controller image is `nginx/nginx-ingress:*`.
3. The product Ingress has class `nginx`, path `/shop/`, and the exact
   `nginx.org/rewrites` value. NIC recorded `AddedOrUpdated` for it.
4. The probe creates a control Ingress `f5nic-control-<hex>` on host
   `control-<hex>.f5nic.test`. It has the same path and backend and no
   annotations. NIC must record `AddedOrUpdated` for it.
5. The probe starts a client Pod `f5nic-client-<hex>` (`quay.io/curl/curl`).
   It sends requests to `http://nginx-ingress-controller.nginx-ingress.svc.cluster.local`:

| Host | Path | Expected status | Expected body | Proves |
|---|---|---|---|---|
| `storefront.example.test` | `/shop/f5nic-<hex>` | 200 | `storefront uri=/f5nic-<hex>` | Routing and the rewrite |
| `control-<hex>.f5nic.test` | `/shop/f5nic-<hex>` | 200 | `storefront uri=/shop/f5nic-<hex>` | Without the annotation, the prefix stays |
| `unknown-<hex>.f5nic.test` | `/shop/f5nic-<hex>` | 404 | any | Routing is by Host, not a catch-all |

The control row is the important one. If the rewrite row passes but the
control row also shows the stripped path, the effect does not come from the
annotation.

The probe writes evidence to `$ARTIFACTS_DIR/f5-nginx-ingress/`:
`product-ingress.json`, one `.txt` file per row, and `versions.json`. On exit it
deletes the client Pod and the control Ingress by exact name.

## Cluster preinstall

```yaml
cluster:
  provider: kind
  k8s_version: v1.36.1
  preinstall:
    - kind: helm
      chart: nginx-stable/nginx-ingress
      version: 2.9.2            # app 5.8.2
      release: nginx-ingress
      namespace: nginx-ingress
      repo:
        name: nginx-stable
        url: "https://helm.nginx.com/stable"
      values: chart-test/fixtures/ingress-controllers/f5-nginx-ingress-values.yaml
      wait: pods-ready
      wait_timeout: 5m
```

The same chart is also at `oci://ghcr.io/nginx/charts/nginx-ingress`.

### Preinstall values rationale

| Value | Setting | Reason |
|---|---|---|
| `controller.service.type` | `ClusterIP` | kind has no cloud LB. The default `LoadBalancer` stays `Pending`. The probe uses the ClusterIP Service |
| `controller.ingressClass.name` | `nginx` | Default. Product Ingress uses it |
| `controller.ingressClass.setAsDefaultIngress` | `false` | An Ingress without a class must not pass by accident |
| `controller.enableSnippets` | default `false` | Proves the annotation works with default controller config |

## Assertions

| Assert | Depth | Proves |
|---|---|---|
| `helm-status-deployed` (nginx-ingress, storefront) | L1 | Both releases installed |
| `pods-ready` (nginx-ingress, storefront) | L2 | Controller and product pods Ready |
| `smoke-script` `f5-nginx-ingress-live.sh` | L3 | Routing with exact status and body, `nginx.org/rewrites` effect against a control, Host isolation |

Hermetic test: `engine/scripts/tests/f5-nginx-ingress-probe.bats`.

## Known gotchas

- **Do not use `kubernetes/ingress-nginx` for new scenarios.** It is retired.
  Keep it only as a legacy lane.
- **Same class name, different controller.** Both controllers create IngressClass
  `nginx`. Always check `spec.controller`.
- **Annotations are not portable.** `nginx.ingress.kubernetes.io/rewrite-target`
  has no effect on NIC. NIC does not log a warning for it. Prove each annotation
  through the data plane.
- **Use a trailing slash on the path.** NIC replaces the path prefix text with
  the rewrite text. The scenario proves the pair `/shop/` + `rewrite=/` only.
  Keep the trailing slash on both sides, or prove the other pair live.
- **`serviceName` in `nginx.org/rewrites` must equal the backend Service name.**
  If it does not match, NIC applies no rewrite and records no error.
- **Two Helm repositories.** `helm.nginx.com/stable` and
  `oci://ghcr.io/nginx/charts` carry the same chart. Pin one version.
- **CRDs.** The chart ships CRDs in `crds/`. Helm does not upgrade or delete them.
  This is not a problem on a fresh kind cluster.

## References

- Chart source: https://github.com/nginx/kubernetes-ingress/tree/main/charts/nginx-ingress
- Ingress annotations: https://docs.nginx.com/nginx-ingress-controller/configuration/ingress-resources/advanced-configuration-with-annotations/
- Rewrites example: https://github.com/nginx/kubernetes-ingress/tree/main/examples/ingress-resources/rewrites
- ingress-nginx retirement: https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/
- Candidate list: `/Users/rohit/Documents/multi-agent-reports/helm-testgrid-matrix-integration-candidates-2026-12.md` (E1)
