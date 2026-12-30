# Secrets Store CSI Driver — Secret Volumes from an External Store

## What

The Secrets Store CSI Driver mounts secrets from an external store into a pod
as a CSI volume. A provider plugin (Vault, AWS, Azure, GCP) fetches the
values. A `SecretProviderClass` tells the provider what to fetch. The driver
can also copy the mounted values into a Kubernetes Secret (`secretObjects`)
so a pod can read them as env vars.

The helm-testgrid-matrix scenario for the driver verifies that a product chart
can:

1. Render a `SecretProviderClass` at `secrets-store.csi.x-k8s.io/v1`.
2. Mount it as a `csi` volume (`driver: secrets-store.csi.k8s.io`) in its pod.
3. Hold no secret value in its values or in its rendered manifests.
4. Receive the value in the mounted file, in the driver-synced Secret and in an
   env var that reads that Secret.

The scenario uses a real provider: the Vault CSI provider with a Vault dev
server in the cluster. It needs no cloud account.

## When

| Situation | Decision |
|---|---|
| Chart renders kind `SecretProviderClass` | Use this primer |
| Chart has a `csi` volume with `driver: secrets-store.csi.k8s.io` | Use this primer |
| Chart renders `ExternalSecret` or `SecretStore` | Use the External Secrets Operator primer, not this one |
| Chart reads a Secret that a customer creates by hand | Not this primer; use a plain Secret fixture |
| Chart mounts a Secret as a `secret` volume (`tls.volumeType: secret`) | This primer does not apply; it does not prove a CSI mount |

## Detection signals

The scanner emits the `secrets-store-csi` signal when the rendered chart has
`kind: SecretProviderClass`. Values keys such as `secretProviderClass`,
`csi.driver` and `secretObjects` are strong hints.

## How

### Integration contract

| Object | Contract |
|---|---|
| `SecretProviderClass` | `spec.provider`, `spec.parameters` (provider specific), optional `spec.secretObjects[]` with `secretName`, `type`, `data[].{objectName,key}` |
| Pod volume | `csi.driver: secrets-store.csi.k8s.io`, `csi.volumeAttributes.secretProviderClass: <name>`, `readOnly: true` |
| Synced Secret | Created by the driver only while a pod mounts the volume; labelled `secrets-store.csi.k8s.io/managed=true`; owned by the pod's controller; not part of the Helm release |
| Pod | Reads the mounted file and, with `secretObjects`, a `secretKeyRef` env var |

For the Vault provider, `spec.parameters` holds `vaultAddress`, `roleName` and
`objects` (a YAML string with `objectName`, `secretPath` and `secretKey`). The
provider logs in to Vault with the pod service account token. Vault must hold
a Kubernetes auth role bound to that service account and namespace.

### Reference product chart

`examples/sample-product-chart/integration-charts/secrets-store-csi/` is a
generated product chart (`ledger-api`). With `csiSecrets.enabled=true` it
renders a `SecretProviderClass` for the Vault provider, mounts it at
`/etc/ledger/secrets`, and reads the synced Secret as `LEDGER_API_TOKEN`.
`LEDGER_API_TOKEN_FILE` names the mounted file. The chart has no token value.

## Cluster preinstall

```yaml
- kind: helm
  chart: secrets-store-csi-driver/secrets-store-csi-driver
  version: 1.6.2
  release: csi-secrets-store
  namespace: kube-system
  repo:
    name: secrets-store-csi-driver
    url: "https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts"
  values:
    syncSecret:
      enabled: true
  wait: pods-ready
  wait_timeout: 5m
- kind: helm
  chart: hashicorp/vault
  version: 0.35.0
  release: vault
  namespace: vault
  repo:
    name: hashicorp
    url: "https://helm.releases.hashicorp.com"
  values:
    injector: {enabled: false}
    server:
      dev: {enabled: true, devRootToken: root}
      postStart: [/bin/sh, -c, "<enable kubernetes auth, write role, put the test value>"]
    csi: {enabled: true}
  wait: pods-ready
  wait_timeout: 5m
```

`syncSecret.enabled=true` is required for `secretObjects`. The Vault
`postStart` hook enables Kubernetes auth, creates the role
(`bound_service_account_names=sample-ledger-api`,
`bound_service_account_namespaces=sample`) and writes the test value. Kubelet
does not mark the container started until the hook ends, so `wait: pods-ready`
holds the product install until Vault is configured.

Product values (`chart-test/fixtures/security/secrets-store-csi-values.yaml`):

```yaml
csiSecrets:
  enabled: true
  provider: vault
  vault:
    address: http://vault.vault.svc:8200
    roleName: ledger-api
    secretPath: secret/data/ledger/api-token
    secretField: token
  syncSecret:
    enabled: true
```

The values name where the secret lives. They do not hold it.

## What the checks prove

The scenario runs two checks that the plain Secret scenarios do not.

### `no-plaintext-secrets` (L0, engine assert)

Runs first. It renders the product chart and scans the values, `product.set`,
listed fixture files and the rendered output. It fails on:

- a PEM `PRIVATE KEY` block;
- a rendered `Secret` with `data` or `stringData` (`allow_secrets` lists names
  that may stay);
- a key that ends in password, token, secret or credential (or `apikey`,
  `privatekey`) with a literal value, and a rendered env entry with such a name
  and a literal `value` (`allow` lists exact finding paths).

A key that starts with `existing` names a Secret and is not a finding.
FINDING lines name the file and the path, never the value. The check also
fails when the chart renders no document, so an empty chart cannot pass.
Hermetic tests: `engine/asserts/tests/no-plaintext-secrets.bats`.

### `secrets-store-csi-live.sh` (L3, `smoke-script`)

`chart-test/assertions/secrets-store-csi-live.sh` runs in sequence and stops at
the first failure:

1. The driver CRDs serve `v1` and the `CSIDriver` object exists.
2. The driver and the Vault provider DaemonSets are fully ready.
3. The release has exactly one `SecretProviderClass`, provider `vault`, with a
   `secretObjects` entry.
4. The expected digest comes from Vault itself (`vault read` in the Vault pod),
   at the `secretPath` and `secretKey` that the `SecretProviderClass` names.
5. `helm get manifest` and `helm get values --all` of the release contain no
   `Secret` and no copy of the value.
6. In every Running product pod: the pod has a CSI volume for the
   `SecretProviderClass`; a `SecretProviderClassPodStatus` with
   `mounted=true` exists for the pod; the mounted file, the file named by
   `LEDGER_API_TOKEN_FILE` and `$LEDGER_API_TOKEN` all have the Vault digest.
   The hash runs inside the pod.
7. The synced Secret has the `secrets-store.csi.k8s.io/managed=true` label,
   an owner reference and no Helm annotation. Its digest equals the Vault
   digest.

The probe never prints, logs or stores a secret value. Evidence goes to
`$ARTIFACTS_DIR/secrets-store-csi-live/`: `digests.txt` and
`synced-secret-metadata.json` (key names only). The probe creates no cluster
objects.

Hermetic tests: `engine/scripts/tests/secrets-store-csi-probe.bats`.

## Variants

| Variant | Scenario file | What it tests |
|---|---|---|
| Vault provider, synced Secret | `security/security-secrets-store-csi-live.yaml` | The driver mounts the Vault value; the chart holds no value |

Not covered yet: secret rotation (`enableSecretRotation`), the `tls.volumeType:
csi` TLS path of `certificates-mounted-tls-certs-csi-secret-store` (that
scenario still mounts a plain Secret), and the AWS, Azure and GCP providers.

## Known gotchas

- **The synced Secret exists only while a pod mounts the volume.** The driver
  creates it at mount time and deletes it when the last pod goes. A
  `secretKeyRef` env var works because kubelet mounts volumes before it starts
  containers. A Secret that no pod mounts is never created.
- **`syncSecret.enabled` is off by default in the driver chart.** Without it
  the driver ignores `secretObjects`, and the pod fails with a missing Secret.
- **A wrong Vault role or service account stalls the pod.** The pod stays in
  `ContainerCreating` with a `FailedMount` event. `helm --wait` then times out.
  The product service account name must match the Vault role binding.
- **Env vars do not refresh.** Rotation updates the file (with
  `enableSecretRotation`) and the synced Secret, but not a running pod's env.
- **`SecretProviderClassPodStatus` is the proof of a mount.** A `secret`
  volume that holds the same bytes passes a file check but proves nothing about
  the driver.
- **Do not print values.** Compare digests only, and hash inside the pod.
- **The Vault dev server is not for production.** It keeps data in memory and
  uses the root token `root`.

## References

- [Secrets Store CSI Driver docs](https://secrets-store-csi-driver.sigs.k8s.io/)
- [Sync as Kubernetes Secret](https://secrets-store-csi-driver.sigs.k8s.io/topics/sync-as-kubernetes-secret)
- [Vault CSI provider](https://developer.hashicorp.com/vault/docs/platform/k8s/csi)
- [Driver Helm chart](https://github.com/kubernetes-sigs/secrets-store-csi-driver/tree/main/charts/secrets-store-csi-driver)
