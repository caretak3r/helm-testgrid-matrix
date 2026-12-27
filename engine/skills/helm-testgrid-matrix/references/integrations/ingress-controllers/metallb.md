# MetalLB — Bare-Metal LoadBalancer

## What

MetalLB is a load-balancer implementation for bare-metal Kubernetes clusters
(using standard routing protocols). On cloud platforms, Kubernetes
`Service.type: LoadBalancer` automatically provisions a cloud load balancer.
On bare-metal clusters (including kind and minikube), no such controller exists
by default — `LoadBalancer` Services remain in a perpetual `Pending` state.

MetalLB fills this gap by assigning IPs from a configurable pool to
`LoadBalancer` Services and advertising them via Layer 2 (ARP/NDP) or BGP.
The helm-testgrid-matrix scenarios for MetalLB verify that the consumer chart can:

1. Deploy the MetalLB controller and speaker on a kind cluster.
2. Use an invocation-exclusive Docker bridge that the kind cluster owns.
3. Configure an `IPAddressPool` and `L2Advertisement` inside that bridge CIDR.
4. Assign an external IP from the pool to the product `LoadBalancer` Service.
5. Get HTTP 200 from a separate Docker container on the owned bridge.

## When

| Situation | Decision |
|---|---|
| Bare-metal / kind / minikube cluster needs `LoadBalancer` Services | MetalLB with IPAddressPool + L2Advertisement |
| Cloud cluster with built-in LB | No MetalLB needed — cloud controller handles it |
| Need BGP-based load balancing (multi-path, ECMP) | MetalLB with BGP mode (advanced, not covered in M15) |
| Simple ARP-based LB with a single IP pool | MetalLB L2 mode (this primer) |
| Multiple IP pools with different subnets | MetalLB with multiple IPAddressPool resources |

**Key differentiator:** MetalLB is the only way to test `service.type:
LoadBalancer` scenarios on kind/minikube. Without it, any scenario that sets
`service.type: LoadBalancer` will hang in `Pending` state with no external IP.

## How

### Integration mechanism

MetalLB operates in two modes:
- **Layer 2 mode** — A single node responds to ARP/NDP requests for the
  LoadBalancer IP. Traffic is sent to one node, then kube-proxy distributes
  to pods. This is the simplest mode and what M15 scenarios use.
- **BGP mode** — Each speaker advertises the LoadBalancer IP to BGP peers.
  Requires an external BGP router. Not used in M15 scenarios.

MetalLB watches for `Service.type: LoadBalancer` resources. When one appears,
the controller allocates an IP from the matching `IPAddressPool` and the
speaker on the appropriate node begins advertising it via ARP.

### Required kind network lifecycle

The MetalLB scenario requires a Docker bridge that only one invocation owns.
`run-scenario.sh` manages it. A scenario asks for the bridge when one of its
`cluster.preinstall` items is a helm chart named `metallb` (`metallb/metallb`,
or an OCI path that ends in `/metallb`). No scenario field and no exported
variable is needed.

1. `run-scenario.sh` sets `CTS_KIND_EXCLUSIVE_NETWORK=1` and
   `KIND_EXPERIMENTAL_DOCKER_NETWORK=$CLUSTER_NAME`.
2. `cluster-up.sh` creates the network `$CLUSTER_NAME` before it creates a new
   kind cluster. The network has two labels:
   `helm-testgrid-matrix.owner=$CLUSTER_NAME` and
   `helm-testgrid-matrix.created-by=engine`. It stops if a network with that
   name exists and has no owner label for this cluster.
3. If cluster creation fails, `cluster-up.sh` removes the network it made.
4. `cluster-down.sh` deletes the cluster, then removes the network. It removes
   a network only if both labels match. It never uses `--force`.
5. `KEEP_CLUSTER=1` and `KEEP_ON_FAILURE=1` keep the network with the cluster.
   Run `cluster-down.sh` later to remove both.
6. `orphan-audit.sh` lists Docker networks that have the owner label, and
   `--fix` removes them.

A network that an outer runner created with only the owner label is used as
it is and is never removed by the engine. Do not use the shared `kind` network
for this scenario. Do not force-remove containers or networks that the
invocation does not own.

### Probe pattern

The assertion verifies the selected node, cluster label, network attachment,
and network owner label before it allocates an address. It then uses an
invocation-owned Docker container to probe the assigned IP:

```bash
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
NETWORK=${KIND_EXPERIMENTAL_DOCKER_NETWORK:?}
docker container inspect "$NODE"
docker network inspect "$NETWORK"

LB_IP=$(kubectl -n sample get svc sample \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
PROBE_ID=$(docker create --network "$NETWORK" \
  --label "helm-testgrid-matrix.owner=$CLUSTER_NAME" \
  --entrypoint curl \
  quay.io/curl/curl:8.20.0 \
  -sS -o /dev/null -w '%{http_code}' --max-time 15 \
  "http://${LB_IP}:80/")
docker start --attach "$PROBE_ID"
docker container inspect --format '{{.State.ExitCode}}' "$PROBE_ID"
docker rm "$PROBE_ID"
```

The real assertion records the exact container ID and removes it from an
`EXIT` trap. It never deletes a pre-existing named container.

### Chart values wiring

The consumer chart (`examples/sample-product-chart/chart`) has a `service.*`
values block. For MetalLB, set `service.type: LoadBalancer`. The chart must
expose `service.type` as a value override — if it hardcodes `ClusterIP`,
MetalLB cannot assign an external IP and the scenario will fail.

## Cluster preinstall

```yaml
- kind: helm
  chart: metallb/metallb
  version: 0.16.1
  release: metallb
  namespace: metallb
  repo:
    name: metallb
    url: "https://metallb.github.io/metallb"
  values:
    controller:
      resources:
        requests:
          cpu: "50m"
          memory: "64Mi"
    speaker:
      resources:
        requests:
          cpu: "50m"
          memory: "64Mi"
    installCRDs: true
  wait: pods-ready
  wait_timeout: 3m
```

After MetalLB is installed, apply an IPAddressPool and L2Advertisement as a
`raw_manifest` preinstall item. The checked-in range is only a bootstrap
placeholder. The assertion replaces it from the owned Docker bridge CIDR.
```yaml
- kind: raw_manifest
  path: chart-test/fixtures/networking/metallb-ip-pool.yaml
  namespace: metallb
```

The fixture file contains:

```yaml
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: chart-test-pool
  namespace: metallb
spec:
  addresses:
    - "172.18.255.200-172.18.255.250"
  autoAssign: true
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: chart-test-l2
  namespace: metallb
spec:
  ipAddressPools:
    - chart-test-pool
```

> **CIDR selection:** The assertion finds the selected kind node container and
> requires one attached network. That network must match
> `KIND_EXPERIMENTAL_DOCKER_NETWORK`, must not be `kind`, and must have the
> label `helm-testgrid-matrix.owner=$CLUSTER_NAME`. The assertion supports `/16`
> and `/24` IPv4 CIDRs. It chooses a 16-address high-range slice that excludes
> the reported gateway and container addresses. Separate owned bridges have
> separate subnets, so concurrent scenarios cannot advertise the same VIP.

### Preinstall values rationale

| Setting | Why |
|---|---|
| `installCRDs: true` | Ensures IPAddressPool and L2Advertisement CRDs are created before applying the raw_manifest |
| `controller.resources` / `speaker.resources` | Reduced footprint for kind clusters (4 CPU / 16 GiB Docker limit) |
| `namespace: metallb` | MetalLB's default namespace; the IPAddressPool and L2Advertisement must be in the same namespace |

## Variants

| Variant | Scenario file | Mechanism | What it tests |
|---|---|---|---|
| Basic LoadBalancer | `networking-metallb-loadbalancer.yaml` | Exclusive Docker bridge + Service.type=LoadBalancer + IPAddressPool + L2Advertisement | MetalLB advertises the assigned IP to a Docker peer; the peer gets HTTP 200 |
| Multiple IP pools | `networking-metallb-multi-pool.yaml` | Multiple IPAddressPools + L2Advertisement | Services in different pools receive IPs from the correct pool |

All scenario YAMLs live under `examples/sample-product-chart/chart-test/scenarios/networking/`.

### Shared scenario shape

Every MetalLB variant shares:
- `cluster.preinstall[0]`: MetalLB helm chart
- `cluster.preinstall[1]`: raw_manifest with IPAddressPool + L2Advertisement
- `product.chart: ./chart`, `product.release: sample`, `product.namespace: sample`
- `product.set.service.type: LoadBalancer`
- `mechanisms: [addon:metallb]` for dashboard rollup

## Assertions

Each MetalLB scenario uses assertion scripts that:

1. Require an invocation-exclusive Docker network with the exact owner label.
2. Verify that the selected kind node belongs to that cluster and network.
3. Configure a collision-free 16-address pool inside the owned network CIDR.
4. Pin the product Service to the corrected pool.
5. Wait for the MetalLB controller and speaker pods.
6. Require `chart-test-l2.spec.ipAddressPools` to contain `chart-test-pool`.
7. Require the assigned external IP to be inside the corrected pool.
8. Create a labeled curl container on the owned Docker bridge.
9. Require HTTP 200, then delete that exact container ID from an `EXIT` trap.

This proves Layer 2 reachability from a peer on the kind Docker bridge. It
does not prove reachability from a physical LAN or public network.

## Known gotchas

- **The scenario requires an exclusive bridge** — The engine sets
  `KIND_EXPERIMENTAL_DOCKER_NETWORK` before kind creates the cluster. The
  network name must equal `CLUSTER_NAME`. Its owner label must also equal
  `CLUSTER_NAME`. The assertion rejects the shared `kind` network, missing
  labels, multiple node networks, and ambiguous IPv4 subnets.

- **The IP pool must use the owned bridge CIDR** — An out-of-range pool can
  assign an unreachable address. The assertion derives the pool from the
  selected node network. It rejects prefixes other than `/16` and `/24`.

- **`Service.status.loadBalancer.ingress` is eventually-consistent** — After
  creating a `LoadBalancer` Service, MetalLB takes 1-5 seconds to allocate
  an IP and update the Service status. Scenarios must poll for the IP rather
  than assuming it is immediately available.

- **L2 mode is single-node** — In Layer 2 mode, traffic is sent to a single
  node (the one that wins the ARP response). This is not a real load balancer
  — it's a failover-capable single-node entry point. For testing purposes
  this is sufficient, but do not expect true load distribution.

- **CRD version** — MetalLB v0.13+ uses `metallb.io/v1beta1` API for
  IPAddressPool and L2Advertisement. Earlier versions used a different API.
  The helm chart v0.16.x installs the correct CRDs automatically.

- **Speaker DaemonSet on every node** — MetalLB speaker runs as a DaemonSet
  on every schedulable node. On kind clusters with 1 control-plane node,
  this is a single pod. If the speaker pod is not Ready on the node with
  the LoadBalancer IP, ARP advertisements will not work.

- **Docker bridge subnets vary** — Do not derive a `/16` from the first two
  octets. Do not retain the fixture placeholder. Inspect the actual network
  that contains the selected kind node.

- **An in-cluster probe is insufficient** — kube-proxy can route a
  LoadBalancer IP inside the cluster without a working Layer 2 advertisement.
  Use the invocation-owned Docker probe on the exclusive bridge.

- **MetalLB webhook requires CRDs first** — The helm chart installs CRDs
  via hooks. The webhook configuration references these CRDs. If applying
  an IPAddressPool via `raw_manifest` immediately after `helm install`,
  wait for the CRD `Established` condition before applying:
  `kubectl wait --for condition=Established crd/ipaddresspools.metallb.io`.

## References

- [MetalLB installation docs](https://metallb.universe.tf/installation/)
- [MetalLB Helm chart](https://artifacthub.io/packages/helm/metallb/metallb)
- [MetalLB IPAddressPool API](https://metallb.universe.tf/configuration/#address-pools)
- [MetalLB L2 mode](https://metallb.universe.tf/concepts/layer2/)
- [Kind LoadBalancer guide](https://kind.sigs.k8s.io/docs/user/loadbalancer/)
