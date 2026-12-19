# gke

**AUTHORED ONLY — not run from this repo.** The runner skips cluster operations
for `cluster.provider: gke`. The dispatcher excludes these scenarios by default.
With `--include-cloud-native`, it records `AUTHORED`. This status gives no
evidence of a successful deployment.

## What

Google Kubernetes Engine (GKE) is Google Cloud's managed Kubernetes service.
GKE provides a control plane operated by Google, integrated with GCP IAM,
networking, logging, and monitoring. For helm-testgrid-matrix, the GKE primer
documents the GCP-specific integrations that a Helm chart may depend on when
deployed to GKE — in particular how the chart can authenticate to GCP services,
secure ingress traffic, leverage the Gateway API, and operate across zones in a
regional cluster.

- **Workload Identity Federation for GKE** lets Pods use Google APIs without
  service account keys. This example uses IAM service account impersonation.
- **Artifact Registry** lets nodes pull private images with their node identity.
- **Private clusters** limit control-plane access and require explicit paths
  for node traffic when the VPC firewall restricts egress.
- **Identity-Aware Proxy (IAP)** — places GCP's managed authentication layer in
  front of a GKE-hosted application, enforcing Google Identity-based access
  before traffic reaches the cluster.
- **GKE Gateway Controller** uses Gateway and HTTPRoute resources to
  configure Google Cloud Application Load Balancers for HTTP and HTTPS.
- **Regional cluster networking** — spreads the control plane and (optionally)
  node pools across multiple zones within a GCP region, using VPC-native alias
  IP ranges for Pod and Service networking.

These features are GKE-specific. They cannot be exercised on kind or minikube
because they depend on GCP infrastructure (IAM, Cloud Load Balancing, GFE,
VPC). The scenarios authored for this integration are **design-only** — they
serve as reference implementations that a user ships to their own GKE cluster.

## Target Kubernetes version

The fixtures target the GKE 1.30 API. Use a supported version for a live cluster.

- For Workload Identity Federation, enable the workload pool on the cluster
  and the GKE metadata server on the Standard node pool.
- For Gateway, verify support for the selected [GatewayClass](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/gateway-api)
  and the `networking.gke.io/v1` policies on the target cluster.
- Regional clusters are available on all GKE versions; VPC-native networking
  is the default since 1.27.

GKE scenarios carry the label
`helm-testgrid-matrix/target-k8s-version: gke-1.30` to pin the expected Kubernetes
API version.

## When

Use GKE cloud-native scenarios when the Helm chart under test:

- Depends on GCP IAM for service-to-service authentication (e.g. accessing
  Cloud Storage buckets, Pub/Sub topics, or Secret Manager secrets). Workload
  Identity is the preferred path — no service-account key files in Secrets.
- Must be exposed through GCP's Identity-Aware Proxy so that only authenticated
  users (Google Workspace, Cloud Identity, or external identities) can reach
  the application. This is common for internal tools, admin dashboards, and
  pre-production environments.
- Leverages the Kubernetes Gateway API and expects a GCP-native load balancer
  (Global external HTTP(S) LB, regional internal LB, or cross-project LB).
- Runs on a regional GKE cluster and needs to verify that Pods are scheduled
  across multiple zones, that Services route to Pods in all zones, and that
  inter-zone network latency is within acceptable bounds.
- Needs an annotated ServiceAccount, a private image, or restricted egress.

**Do not use** GKE scenarios if:

- You need to test TLS certificate lifecycle — use the `cert-manager` *local*
  scenarios instead. GKE scenarios assume cert-manager is already provisioned
  or that certificates are provisioned via GCP Certificate Manager.
- You are testing a service mesh (Istio, Linkerd) — use the `service-mesh/`
  local scenarios. Mesh scenarios on GKE add the additional dimension of
  GCP load balancer interaction, which is beyond the current scenario scope.
- You are testing policy enforcement (Gatekeeper, Kyverno) — use the `policy/`
  local scenarios. GKE Policy Controller (the managed variant) is not in scope.

## How

### Offline checks

From the repository root, run the scenario schema sweep and the GKE tests.

```bash
bash engine/scripts/sweep-scenarios.sh
bats engine/scripts/tests/gke-authored.bats
```

The tests render the sample chart with each variant's `product.values`.
They compare the rendered HTTPRoute, Service and Pod port with the Gateway
and policy fixtures. They use simulated Kubernetes responses for the token
projection and network endpoint group (NEG) checks. These tests require
no cluster, credentials or image download.

### Consumer chart wiring

Paths in the scenarios start at the sample project root. The values files
are in `chart-test/fixtures/cloud-native/gke/`. Apply them in the listed
order. Replace the placeholders in a private copy for your environment.
Keep credentials out of the values files.

| Variant | Values files in order | Chart settings |
|---|---|---|
| Workload Identity | `workload-identity-values.yaml` | `serviceAccount.create`, `serviceAccount.name`, `serviceAccount.annotations` |
| Artifact Registry | `artifact-registry-values.yaml` | `image.repository`, `image.tag`, `imagePullSecrets`, `serviceAccount.create` |
| Private cluster | `artifact-registry-values.yaml`, `private-egress-values.yaml` | Same image settings plus `networkPolicy` |
| Both Gateways | `gateway-values.yaml` | `gatewayRoute.enabled`, `gatewayRoute.parentRef.name`, `gatewayRoute.parentRef.sectionName` |

The sample chart ignores `gke.*` values. The Gateway scenarios supply the
provider resources through `cluster.preinstall`. Helm creates the HTTPRoute
and Service. The separate IAP Ingress example requires consumer chart support.

## Credential prerequisites

These prerequisites apply only to an operator's GKE environment. Select
the IAM grants for the applicable variant.

### gcloud authentication

```bash
# Authenticate as a user with GKE admin + IAM admin permissions
gcloud auth login

# Set the project
gcloud config set project <YOUR_GCP_PROJECT_ID>

# Verify access
gcloud container clusters list
```

### Workload Identity IAM bindings

Enable the IAM Service Account Credentials API. Grant the following member
`roles/iam.workloadIdentityUser` on the target IAM service account.

```text
serviceAccount:<REPLACE_WITH_CLUSTER_PROJECT_ID>.svc.id.goog[sample/helm-testgrid-matrix-gke-sa]
```

Use the cluster project ID for the workload pool. Use the target IAM
service account email in the chart annotation and the expected assertion.
Give that account only the permissions the application needs on each resource.
Helm creates the Kubernetes ServiceAccount (KSA). The IAM binding is external.

### IAP OAuth consent screen

The external Gateway example uses a custom OAuth 2.0 client.

1. Go to **APIs & Services** → **OAuth consent screen** in the GCP Console.
2. Configure the consent screen (Internal for Google Workspace orgs, External
   for consumer identities).
3. Go to **APIs & Services** → **Credentials** and create an OAuth 2.0 Client ID
   of type **Web application**.
4. Store the client secret outside the repository. For the external Gateway,
   supply the client ID in the policy and reference the existing Kubernetes
   Secret by name. Keep the secret value out of Helm values and scenario YAML.

### GKE Gateway Controller prerequisites

Use a VPC-native cluster with HTTP Load Balancing and the Standard Gateway
API channel enabled. Check the installed classes and policy resources.

```bash
kubectl get gatewayclass gke-l7-global-external-managed gke-l7-rilb
kubectl api-resources --api-group=networking.gke.io
```

Check that the selected class reports `Accepted=True`. For the regional
internal Gateway, reserve a [proxy-only subnet](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/deploying-gateways)
in the cluster VPC and region. Permit proxy and health check traffic to
the Pod port. Use a client with a route to the private address.

## Cluster prerequisites

Select the settings for your variant. The regional example below uses
the release channel default. For a private cluster, also review the
[private endpoint and egress requirements](#private-cluster).

### GKE version

```bash
# Example regional Standard cluster
gcloud container clusters create helm-testgrid-matrix-gke \
  --region us-central1 \
  --release-channel regular \
  --workload-pool "<YOUR_GCP_PROJECT_ID>.svc.id.goog" \
  --gateway-api standard \
  --num-nodes 3 \
  --machine-type e2-standard-4
```

### Required add-ons

| Add-on | Required for | Enabled by default? |
|---|---|---|
| Workload Identity (GKE metadata server) | Workload Identity scenarios | Yes, when `--workload-pool` is set |
| GKE Gateway Controller | Gateway API scenarios | Verify the Standard Gateway API channel |
| HTTP Load Balancing | IAP, Gateway scenarios | Yes |
| Cloud Operations (logging + monitoring) | Observability (all scenarios) | Yes |
| Network policy enforcement | Private cluster Pod egress | Use a network plugin that enforces egress policies |

### VPC-native networking

All GKE scenarios assume **VPC-native (alias IP) networking**. This is the
default for GKE 1.27+ clusters and is required for:

- Workload Identity (the GKE metadata server uses Pod IPs to identify callers)
- Regional cluster networking (Pod IPs must be routable across zones)
- GKE Gateway Controller (the controller creates L7 ILB configurations that
  reference Pod endpoints by IP).

Verify your cluster uses VPC-native mode:

```bash
gcloud container clusters describe <CLUSTER_NAME> --region <REGION> \
  --format "value(ipAllocationPolicy.useIpAliases)"
# Must return: True
```

### Network mode for regional scenarios

Regional GKE scenarios expect:

- **3 nodes minimum** (one per zone in the region, e.g. `us-central1-a`,
  `us-central1-b`, `us-central1-c`)
- **Node auto-repair and auto-upgrade enabled** (default on GKE)
- **Pod anti-affinity rules** in the product chart so that replicas spread
  across zones

No scenario exercises multi-cluster or multi-region topologies — the scope is
a single regional GKE cluster.

## Variants

The scenario files are in
`examples/sample-product-chart/chart-test/scenarios/cloud-native/`.
Each file has `cluster.provider: gke` and `tier: authored-only`.

| Variant | File | GCP feature | What it exercises |
|---|---|---|---|
| workload-identity | `cloud-native-gke-workload-identity.yaml` | Workload Identity Federation | Annotated KSA and projected token mount |
| artifact-registry | `cloud-native-gke-artifact-registry.yaml` | Artifact Registry | Private image with no pull secrets |
| private-cluster | `cloud-native-gke-private-cluster.yaml` | Private networking | Private nodes, private endpoint and Pod egress isolation |
| iap | `cloud-native-gke-iap.yaml` | IAP | BackendConfig with IAP enabled; Ingress references it; smoke-script verifies IAP redirect (HTTP 302) |
| gateway-controller | `cloud-native-gke-gateway-controller.yaml` | Global external HTTPS | Cloud Armor, IAP, client IP affinity, backend timeout and NEG readiness |
| gateway-internal | `cloud-native-gke-gateway-internal.yaml` | Regional internal HTTP | Private listener, backend timeout and NEG readiness |
| regional-networking | `cloud-native-gke-regional-networking.yaml` | Regional cluster networking | Pod spread across zones; smoke-script verifies ≥ 2 zones and inter-zone Service reachability |

### workload-identity

The chart creates `helm-testgrid-matrix-gke-sa` in `sample`, sets
`iam.gke.io/gcp-service-account` and selects the KSA in the Deployment.
The standalone `workload-identity-binding.yaml` shows the equivalent KSA
for external management. Do not preinstall it alongside the Helm release.

Kubernetes admission normally adds a [projected token volume](https://kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin/#bound-service-account-token-volume-mechanism).
The smoke script checks each selected Pod for the KSA and a read-only
mount of the same volume that supplies `serviceAccountToken.path: token`.
It inspects the Pod specification only. It never reads or prints a token.

The projected token targets the Kubernetes API. For Google API requests,
the [GKE metadata server](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/workload-identity)
requests a separate KSA token for exchange. The mount check cannot establish
that exchange or the permissions of the IAM service account.

### artifact-registry

Mirror the sample nginx image and tag into a private Docker repository.
Set the project, repository and location in the image path. Grant
`roles/artifactregistry.reader` to the **node service account** on that
repository, including when the repository is in a different project. Check
that the node access scope permits storage reads. See [GKE image pulls](https://docs.cloud.google.com/artifact-registry/docs/integrate-gke).

The kubelet pulls the image before the application starts. Workload Identity
permissions on the Pod cannot fix a denied pull. Check that both the Pod
template and the chart KSA omit `imagePullSecrets`. A live check would also
need an uncached image, a successful pull event and a Ready Pod.

### private-cluster

`cluster.config` points to a GKE 1.30 configuration excerpt for review.
It selects private nodes and a private IP endpoint. Reserve a non-overlapping
control-plane range. To use the [current GKE API](https://docs.cloud.google.com/kubernetes-engine/docs/reference/rest/v1/projects.locations.clusters),
replace the two legacy booleans with `networkConfig.defaultEnablePrivateNodes: true`
and `controlPlaneEndpointsConfig.ipEndpointsConfig.enablePublicEndpoint: false`.

Review these paths before a deny-all VPC egress rule. Preserve the
[GKE firewall rules](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/firewall-rules)
for the cluster's network topology.

| Source | Destination | Required access |
|---|---|---|
| Authorized admin host | Private API endpoint | Routed private access on TCP 443 from approved source ranges |
| Nodes | Control plane | TCP 443 and, with Konnectivity, TCP 8132 |
| Peered control plane | Nodes | TCP 443 and 10250. Check actual backend ports for webhooks. |
| Nodes | DNS resolver and Google services | DNS resolution and TCP 443 to Google APIs and Artifact Registry via [Private Google Access](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/legacy/network-isolation) |

Use Cloud NAT or an approved proxy for required public destinations.
The sample serves static content. Its egress-only NetworkPolicy selects
`app: sample` and grants no outbound connections, including DNS. Other
policies can add permissions. Review their combined effect. The Pod policy
does not configure VPC firewalls or control node image pulls.

### iap

This variant verifies that IAP is correctly configured as the authentication
layer for the product chart's Ingress.

**Key preinstall items:**

```yaml
# BackendConfig enabling IAP
kind: raw_manifest
path: chart-test/fixtures/cloud-native/gke/iap-backendconfig.yaml
```

The fixture contains:

```yaml
apiVersion: cloud.google.com/v1
kind: BackendConfig
metadata:
  name: helm-testgrid-matrix-iap-config
spec:
  iap:
    enabled: true
    oauthclientCredentials:
      secretName: helm-testgrid-matrix-iap-secret
```

**Smoke-script behavior:** Curls the Ingress external IP. Expects an HTTP 302
redirect to `accounts.google.com` (the IAP authentication flow). Then follows
the redirect chain to confirm the IAP cookie is set. Does **not** attempt to
complete a full OAuth login — that requires a real browser session.

### gateway-controller and gateway-internal

Select one row for each release. Separate namespaces keep the two Services
and their [backend policies](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/configure-gateway-resources)
independent. Create the namespace before you apply the scenario manifests.

| GatewayClass | Namespace | Gateway and GCPBackendPolicy | Frontend |
|---|---|---|---|
| `gke-l7-global-external-managed` | `sample` | `gateway-external.yaml` | Public HTTPS on 443 |
| `gke-l7-rilb` | `sample-internal` | `gateway-internal.yaml` | Private HTTP on 80 |

For external HTTPS, replace `gateway.example.com` with your DNS name and
use a matching [global certificate](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/secure-gateway)
in `networking.gke.io/pre-shared-certs`. Provide an existing global Cloud
Armor policy named `sample-gateway-armor` or change `securityPolicy` to its
name. Set `iap.clientID` and supply the referenced `sample-gateway-iap`
Secret in `sample`. Grant IAP access to the test identity. The external
policy sets `sessionAffinity.type` to `CLIENT_IP`. Both policies set
`timeoutSec` to 40 seconds.

In each namespace, apply the selected manifest and `gateway-healthcheck.yaml`.
Install release `sample` with `gateway-values.yaml`. The HTTPRoute selects
listener `web` on `sample-gateway` and sends traffic to Service `sample` on
port 80. Both policies target this Service in the same namespace. The
HealthCheckPolicy sends HTTP `GET /` to Pod port 80 every 10 seconds with
a 5-second timeout. Expect HTTP 200. Gateway does not infer the probe from
the Deployment. Keep the health check path and port aligned with the app.

#### Check Gateway and NEG readiness

1. Wait for the HTTPRoute to report `Accepted=True` for `sample-gateway`.
   Check both policies for `Attached=True` and examine any rejection events.
2. Let GKE manage the Service's `cloud.google.com/neg` annotation. Check
   `cloud.google.com/neg-status` for the NEG name at port 80 and its zones.
   Pods created before NEG registration can lack the readiness gate. Check
   new Pods after registration if the gate is absent.
3. After reconciliation, use the scenario smoke script to inspect the
   Gateway address and `Programmed=True`. Every selected Pod must be Ready
   and have the `cloud.google.com/load-balancer-neg-ready` gate set to true.
   The [NEG controller](https://github.com/kubernetes/ingress-gce/blob/master/pkg/neg/readiness/reflector.go)
   can also set this gate on timeout or [without a health check](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/standalone-neg).
   The script requires reason `LoadBalancerNegReady` and the Service NEG name
   in the condition message. It fails if the controller omits that evidence.
4. For live verification, compare backend health with Pod IPs and ports in
   each zone. From the VPC, check that the internal address serves the app.
   For external HTTPS, test an allowed request with IAP access, a request
   without access and a request blocked by a known Cloud Armor rule. Confirm
   each outcome in the load balancer logs. These checks require an operator.

### regional-networking

This variant verifies that Pods are spread across multiple zones in a
regional GKE cluster and that inter-zone Service routing works.

**Smoke-script behavior:**

1. Lists Pod nodes and extracts their zone labels
   (`topology.kubernetes.io/zone`).
2. Asserts that at least 2 distinct zones are present.
3. Port-forwards to one Pod in zone A and curls a Pod IP in zone B through
   the ClusterIP Service, verifying that the Service routes across zones.
4. Captures and reports per-hop latency (optional benchmark mode).

No additional preinstall items are required beyond the standard GKE cluster
configuration described in the Cluster prerequisites section.

## Assertions

| Type | What it verifies |
|---|---|
| `helm-status-deployed` | Product chart installed successfully |
| `pods-ready` | Selected Pods report Ready |
| `serviceaccount-annotations` | The rendered KSA carries the expected IAM email |
| `imagepullsecrets-present` | Both the Pod template and KSA omit pull secrets |
| `network-policy` | The chart renders a NetworkPolicy |
| `smoke-script` | Workload Identity inspects Pod specs. Both Gateways inspect controller status at L1. |

The projection and Gateway scripts require `KUBE_CONTEXT`, `NAMESPACE` and
`RELEASE`. Local tests use stubs. They provide no live traffic evidence.

## Known gotchas

- **Workload Identity propagation delay** — Allow time for IAM changes to
  propagate. The projection check does not query IAM or retry API calls.

- **IAP BackendConfig applies per-ServicePort**: The BackendConfig resource
  is referenced from the Service via the `cloud.google.com/backend-config`
  annotation with a JSON map of port names to BackendConfig names. If your
  Service exposes multiple ports, ensure the BackendConfig is attached to
  the correct port.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: helm-testgrid-matrix-iap-svc
  annotations:
    cloud.google.com/backend-config: '{"http": "helm-testgrid-matrix-iap-config"}'
```

- **Gateway provisioning** can take several minutes. The smoke script
  checks one snapshot. Both listeners restrict routes to the same namespace
  with `allowedRoutes.namespaces.from: Same`.

- **Regional cluster zone skew**: In a regional GKE cluster, the control
  plane runs in all three zones, but node pools may be zonal (one zone) or
  regional (spanning all zones). The regional-networking scenario expects
  a regional node pool. With zonal node pools in a regional cluster, you will
  only see pods in one zone — the assertion will fail. Verify with:

  ```bash
  gcloud container node-pools describe default-pool \
    --cluster <CLUSTER_NAME> --region <REGION> \
    --format "value(config.locations)"
  ```

- **VPC-native is irreversible after cluster creation**: If your cluster was
  created without VPC-native networking (routes-based), you cannot convert it
  to VPC-native. You must recreate the cluster. This is why the GKE cluster
  creation command in the Cluster prerequisites section includes (implicitly)
  VPC-native defaults.

- **GKE metadata server is per-node, not per-cluster**: The Workload Identity
  metadata server runs at `169.254.169.254` on every node. If you use
  `hostNetwork: true` pods, they will NOT reach the metadata server because
  `hostNetwork` bypasses the GKE-managed IP tables rules. The product chart's
  pods must NOT use `hostNetwork: true` for Workload Identity scenarios.

- **IAP attachment** depends on the controller. Use `BackendConfig` for
  Ingress and `GCPBackendPolicy` for the external Gateway. Keep these
  examples on separate Services.

- **IAM bindings use workload identity federation, not service account keys**:
  The smoke-scripts explicitly do NOT use JSON key files. If your GCP project
  has the `iam.disableServiceAccountKeyCreation` org policy, these scenarios
  are fully compatible because they rely exclusively on workload identity
  federation.

## References

- [GKE documentation](https://cloud.google.com/kubernetes-engine/docs)
- [Workload Identity for GKE](https://cloud.google.com/kubernetes-engine/docs/how-to/workload-identity)
- [Enabling IAP for GKE](https://cloud.google.com/iap/docs/enabling-kubernetes-howto)
- [GKE Gateway Controller](https://cloud.google.com/kubernetes-engine/docs/concepts/gateway-api)
- [Gateway API specification](https://gateway-api.sigs.k8s.io/)
- [Regional clusters](https://cloud.google.com/kubernetes-engine/docs/concepts/regional-clusters)
- [VPC-native clusters](https://cloud.google.com/kubernetes-engine/docs/concepts/alias-ips)
- [BackendConfig for GKE Ingress](https://cloud.google.com/kubernetes-engine/docs/how-to/backendconfig)
- [GKE IAM roles reference](https://cloud.google.com/kubernetes-engine/docs/how-to/iam)
