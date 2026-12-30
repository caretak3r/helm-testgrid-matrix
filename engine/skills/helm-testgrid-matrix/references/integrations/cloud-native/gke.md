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
- The examples use a regional cluster with VPC-native networking.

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
- Needs to check the rendered `iam.gke.io/gcp-service-account` annotation,
  a private image, or restricted egress. Test Google API access separately
  on GKE.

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
bats engine/scripts/tests/gke-authored.bats engine/scripts/tests/gke-autopilot.bats
```

The tests render the sample chart with each variant's `product.values`.
They compare the rendered HTTPRoute, Service and Pod port with the Gateway
and policy fixtures. They use simulated Kubernetes responses for the token
projection and network endpoint group (NEG) checks. These tests require
no cluster, credentials or image download.

For a changed variant, lint its YAML and render the chart with the same
values and namespace as the scenario. Run this Workload Identity example
from the repository root.

```bash
project=examples/sample-product-chart
values="$project/chart-test/fixtures/cloud-native/gke/workload-identity-values.yaml"
yamllint -s "$project/chart-test/scenarios/cloud-native/cloud-native-gke-workload-identity.yaml" "$values"
helm lint "$project/chart" -f "$values"
helm template sample "$project/chart" -n sample -f "$values"
```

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

For manual checks, replace the placeholders with your regional cluster's
settings. Use an identity authorized for the selected operations.
[Fetching credentials](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/cluster-access-for-kubectl)
switches the current kubectl context. Verify it before you apply manifests.

```bash
CLUSTER_PROJECT_ID="<REPLACE_WITH_CLUSTER_PROJECT_ID>"
CLUSTER_NAME="helm-testgrid-matrix-gke"
REGION="us-central1"
gcloud auth login
gcloud config set project "$CLUSTER_PROJECT_ID"
gcloud container clusters list

# For a new cluster, complete the cluster prerequisites before this step.
gcloud container clusters get-credentials "$CLUSTER_NAME" --region "$REGION"
kubectl config current-context
```

For each `raw_manifest`, run `kubectl apply --dry-run=client -f "$manifest"`
with `manifest` set to the file path. Client validation can use cluster
discovery. Check the manifest against the target cluster's CRDs before
installation. Apply the prerequisites and install the chart yourself.
The runner skips GKE even with credentials.

### Workload Identity IAM bindings

Enable the IAM Service Account Credentials API. Follow the
[GKE impersonation procedure](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/workload-identity).
Helm creates the Kubernetes ServiceAccount (KSA) in `sample`. You create
the IAM binding outside Helm. Use the cluster project ID for the workload
pool, even if the IAM service account belongs to a different project.

```bash
IAM_PROJECT_ID="$CLUSTER_PROJECT_ID"  # Change for a separate IAM project.
IAM_SA=helm-testgrid-matrix-gke-sa
IAM_EMAIL="${IAM_SA}@${IAM_PROJECT_ID}.iam.gserviceaccount.com"

# Skip creation if this IAM service account already exists.
gcloud iam service-accounts create "$IAM_SA" --project "$IAM_PROJECT_ID" \
  --display-name "helm-testgrid-matrix GKE Workload Identity"

# Allow the named KSA to impersonate the IAM service account.
gcloud iam service-accounts add-iam-policy-binding "$IAM_EMAIL" \
  --project "$IAM_PROJECT_ID" --role roles/iam.workloadIdentityUser \
  --member "serviceAccount:${CLUSTER_PROJECT_ID}.svc.id.goog[sample/helm-testgrid-matrix-gke-sa]"
gcloud iam service-accounts get-iam-policy "$IAM_EMAIL" --project "$IAM_PROJECT_ID"
```

Check the member and role in the policy. Replace `<REPLACE_WITH_GCP_SA_EMAIL>`
with the value of `IAM_EMAIL` in both the chart annotation and the scenario's
`serviceaccount-annotations` assertion.

Grant resource access separately. The sample needs no Cloud Storage role.
For an application that reads objects in one test bucket, grant
[Storage Object Viewer](https://docs.cloud.google.com/storage/docs/access-control/iam-roles)
on that bucket.

```bash
gcloud storage buckets add-iam-policy-binding "gs://<REPLACE_WITH_BUCKET>" \
  --member "serviceAccount:${IAM_EMAIL}" --role roles/storage.objectViewer
```

Use this alternative only if the application needs to read objects in
**every bucket** in a dedicated test project.

```bash
gcloud projects add-iam-policy-binding "<REPLACE_WITH_STORAGE_PROJECT_ID>" \
  --member "serviceAccount:${IAM_EMAIL}" --role roles/storage.objectViewer
```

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

Use a VPC-native cluster with HTTP Load Balancing. If the Standard Gateway
API channel is disabled on an existing regional cluster,
[enable it](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/deploying-gateways)
and allow several minutes for the controller to install the classes.

```bash
gcloud container clusters update "$CLUSTER_NAME" --region "$REGION" \
  --gateway-api=standard
```

List the installed classes and check the resources for the two examples.
Other classes, such as `gke-l7-regional-external-managed` and `gke-l7-gxlb`,
are outside these scenarios.

```bash
kubectl get gatewayclasses.gateway.networking.k8s.io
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
gcloud container clusters create "$CLUSTER_NAME" \
  --region "$REGION" \
  --release-channel regular \
  --workload-pool "${CLUSTER_PROJECT_ID}.svc.id.goog" \
  --gateway-api standard \
  --num-nodes 3 \
  --machine-type e2-standard-4
```

### Required add-ons

| Add-on | Required for | Enabled by default? |
|---|---|---|
| Workload Identity (GKE metadata server) | Workload Identity scenarios | New Standard node pools inherit the cluster setting. Check existing pools for `--workload-metadata=GKE_METADATA`. |
| GKE Gateway Controller | Gateway API scenarios | Verify the Standard Gateway API channel |
| HTTP Load Balancing | IAP, Gateway scenarios | Yes |
| Cloud Operations (logging + monitoring) | Observability (all scenarios) | Yes |
| [Network policy enforcement](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/network-policy) | Private cluster Pod egress | For Calico on a new Standard cluster, add `--enable-network-policy`. Autopilot and GKE Dataplane V2 enforce policies automatically. |

On an existing Standard cluster that needs Calico, first enable the
NetworkPolicy add-on with `--update-addons=NetworkPolicy=ENABLED`. Then
enable enforcement with `--enable-network-policy`. Plan for node recreation.
If you combine egress isolation with Workload Identity, allow access to
the metadata server for your network plugin.

### VPC-native networking

All GKE scenarios assume [VPC-native networking](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/alias-ips).
This is the default for new clusters. The Gateway examples require it
because their network endpoint groups use Pod IP addresses.

Verify your cluster uses VPC-native mode:

```bash
gcloud container clusters describe "$CLUSTER_NAME" --region "$REGION" \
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
| autopilot | `cloud-native-gke-autopilot.yaml` | General-purpose Autopilot | Resource ratios, ephemeral storage and Restricted Pod Security |
| workload-identity | `cloud-native-gke-workload-identity.yaml` | Workload Identity Federation | Annotated KSA and projected token mount |
| artifact-registry | `cloud-native-gke-artifact-registry.yaml` | Artifact Registry | Private image with no pull secrets |
| private-cluster | `cloud-native-gke-private-cluster.yaml` | Private networking | Private nodes, private endpoint and Pod egress isolation |
| iap | `cloud-native-gke-iap.yaml` | IAP | Operator check for an IAP redirect through Ingress |
| gateway-controller | `cloud-native-gke-gateway-controller.yaml` | Global external HTTPS | Cloud Armor, IAP, client IP affinity, backend timeout and NEG readiness |
| gateway-internal | `cloud-native-gke-gateway-internal.yaml` | Regional internal HTTP | Private listener, backend timeout and NEG readiness |
| regional-networking | `cloud-native-gke-regional-networking.yaml` | Regional cluster networking | Operator check for Pod placement in at least two zones and inter-zone Service reachability |

### autopilot

Use `autopilot-values.yaml` for the non-root sample in `sample-autopilot`.
The [local Kyverno simulator](../../../engine/policies/kyverno/gke-autopilot/README.md)
checks a strict profile on kind. On GKE Autopilot, compare the admitted
Pod's requests, limits and security contexts with the rendered Deployment.
Record any adjustments and verify that the Pods become ready. The cloud
scenario stays authored-only.

### workload-identity

The chart creates `helm-testgrid-matrix-gke-sa` in `sample`, sets
`iam.gke.io/gcp-service-account` and selects the KSA in the Deployment.
The standalone sample `workload-identity-binding.yaml` defines only an
annotated KSA for external management. Replace the namespace and email
placeholders if you use it. It creates no Google IAM binding. Do not
preinstall it alongside the Helm-managed KSA.

Kubernetes admission normally adds a [projected token volume](https://kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin/#bound-service-account-token-volume-mechanism).
The smoke script checks each selected Pod for the KSA and a read-only
mount of the same volume that supplies `serviceAccountToken.path: token`.
It inspects the Pod specification only. It never reads or prints a token.

The projected token targets the Kubernetes API. For Google API requests,
the [GKE metadata server](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/workload-identity)
requests a separate KSA token for exchange. The mount check cannot establish
that exchange or the permissions of the IAM service account.

The metadata token endpoint is
`http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token`.
It requires the `Metadata-Flavor: Google` header. Keep the response out of
test logs and artifacts.

For a live check, use a Google client library with Application Default
Credentials in a Pod that uses this KSA. For the bucket example, list
objects in the designated bucket. Confirm the expected identity and result
without logging credentials. Listing all buckets in a project requires
different permissions.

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

Use this variant to check IAP on the product chart's Ingress.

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

For a manual check, open the Ingress HTTPS URL in a fresh browser session.
Check the redirect to sign-in. Complete the login with an authorized
identity and check the application response.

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
3. Set `NAMESPACE` to the release namespace. After reconciliation, read
   the address with
   `kubectl -n "$NAMESPACE" get gateway sample-gateway -o jsonpath='{.status.addresses[0].value}'`.
   The smoke script checks for an address and `Programmed=True`. Each
   selected Pod must be Ready and have the
   `cloud.google.com/load-balancer-neg-ready` gate set to true.
   The [NEG controller](https://github.com/kubernetes/ingress-gce/blob/master/pkg/neg/readiness/reflector.go)
   can also set this gate on timeout or [without a health check](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/standalone-neg).
   The script requires reason `LoadBalancerNegReady` and the Service NEG name
   in the condition message. For a Pod on a node in a non-default subnet, the
   controller sets the gate without a NEG name (message `Pod belongs to a node
   in non-default subnet.`). The script accepts only that message as the
   exception. That case has no health evidence. Any other message that omits
   the NEG name fails.
4. For live verification, compare backend health with Pod IPs and ports in
   each zone. From the VPC, send `GET /` to the internal address. Check
   for HTTP 200 and the expected application response body.
   For external HTTPS, test an allowed request with IAP access, a request
   without access and a request blocked by a known Cloud Armor rule. Confirm
   each outcome in the load balancer logs. These checks require an operator.

### regional-networking

For a manual check, look up `topology.kubernetes.io/zone` on the nodes
that host the Pods. Check for at least two distinct zones. Send a request
from a Pod in one zone to the ClusterIP Service. Use backend logs to
confirm a response from a Pod in another zone. Record latency if needed.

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

Smoke script paths resolve from `PROJECT_DIR`, the sample project root.
The two scripts in `chart-test/assertions/cloud-native/gke/` are
`workload-identity.sh` and `gateway-controller.sh`. For manual use, select
the correct kubeconfig with `KUBECONFIG` and set `KUBE_CONTEXT`, `NAMESPACE`
and `RELEASE`. Local tests use stubs. They provide no live traffic evidence.
The IAP Ingress and regional networking scenarios describe operator checks.
Their referenced smoke scripts are absent from the sample project.

## Known gotchas

- **Workload Identity propagation delay** — A new [IAM policy binding](https://docs.cloud.google.com/iam/docs/access-change-propagation)
  usually takes about two minutes to take effect. It can take seven minutes
  or longer. If a live request returns 403 just after a grant, verify the
  member and role, then retry with backoff. The projection check does not
  query IAM or retry API calls.

- **IAP BackendConfig** — Use the [Service annotation](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/ingress-configuration)
  to select the port that the Ingress references. This example uses the
  Service port named `http`.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: helm-testgrid-matrix-iap-svc
  annotations:
    cloud.google.com/backend-config: '{"ports": {"http": "helm-testgrid-matrix-iap-config"}}'
```

- **Gateway provisioning** can take several minutes. The smoke script
  checks one snapshot. Both listeners restrict routes to the same namespace
  with `allowedRoutes.namespaces.from: Same`. For a route in another
  namespace, set the Gateway namespace in the route's `parentRefs` and
  permit the route namespace in the listener's `allowedRoutes`. A backend
  Service in a different namespace from the route needs a
  [ReferenceGrant](https://gateway-api.sigs.k8s.io/reference/api-types/referencegrant/)
  in the Service namespace.

- **Regional cluster zone skew** — A regional control plane does not
  guarantee multi-zone Pod placement. Check the node pool locations before
  you test routing across zones.

  ```bash
  gcloud container node-pools describe default-pool \
    --cluster "$CLUSTER_NAME" --region "$REGION" \
    --format "value(locations)"
  ```

- **VPC-native is irreversible after cluster creation**: If your cluster was
  created without VPC-native networking (routes-based), you cannot convert it
  to VPC-native. You must recreate the cluster. This is why the GKE cluster
  creation command in the Cluster prerequisites section includes (implicitly)
  VPC-native defaults.

- **GKE metadata server** — Use a node pool with the GKE metadata server
  enabled. Keep `hostNetwork` disabled. Requests from host-network Pods
  go to the Compute Engine metadata server.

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
