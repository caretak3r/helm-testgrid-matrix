# External Secrets Operator — Secret Delivery from an External Store

## What

External Secrets Operator (ESO) reads values from an external secret store
and writes them into Kubernetes Secrets. A product chart integrates with ESO
when it ships an `ExternalSecret` (and often a `SecretStore`) instead of a
plain `Secret`, and its pods read the Secret that ESO creates.

The helm-testgrid-matrix scenario for ESO verifies that a product chart can:

1. Render a `SecretStore` and an `ExternalSecret` at `external-secrets.io/v1`.
2. Get the `ExternalSecret` to `Ready=True` against a live ESO controller.
3. Let ESO, not Helm, create and own the target Secret.
4. Deliver the expected value to every running product pod, as an env var
   and as a mounted file.

The scenario uses the ESO built-in `fake` provider. It needs no cloud account,
no Vault and no network egress.

## When

| Situation | Decision |
|---|---|
| Chart renders kind `ExternalSecret`, `SecretStore`, `ClusterSecretStore` or `PushSecret` | Use this primer |
| Chart reads a Secret that a customer creates by hand | Not ESO; use a plain Secret fixture |
| Chart still renders `external-secrets.io/v1beta1` | The scenario must FAIL; ESO v2.x does not serve `v1beta1` |
| Chart mounts secrets through the CSI driver (`SecretProviderClass`) | Use the Secrets Store CSI primer, not this one |

## Detection signals

The chart integrates with ESO when the rendered chart has one of these
signals. The engine scanner does not detect them yet; the proposed signal
name is `external-secrets`.

- `kind: ExternalSecret`
- `kind: SecretStore` or `kind: ClusterSecretStore`
- `kind: PushSecret`
- `apiVersion: external-secrets.io/*`

Values keys such as `externalSecrets.enabled`, `secretStoreRef` or
`remoteRef` are strong hints. The integration objects are usually behind a
values toggle.

## How

### Integration contract

| Object | Contract |
|---|---|
| `SecretStore` (namespaced) | `spec.provider.<provider>`; the scenario uses `spec.provider.fake.data[]` with `key`, `value`, optional `version` |
| `ExternalSecret` | `spec.secretStoreRef.{name,kind}`, `spec.refreshInterval`, `spec.target.name`, `spec.target.creationPolicy: Owner`, `spec.data[].{secretKey,remoteRef.key}` |
| Target Secret | Created by ESO, with a controller `ownerReference` to the `ExternalSecret`; not part of the Helm release |
| Pod | Reads the target Secret through `secretKeyRef` and/or a `secret` volume |

### Reference product chart

`examples/sample-product-chart/integration-charts/external-secrets/` is a
generated product chart (`ledger-api`). With `externalSecrets.enabled=true` it
renders a fake-provider `SecretStore` and an `ExternalSecret`. Its pod reads
the target Secret as `LEDGER_API_TOKEN` and as the file named by
`LEDGER_API_TOKEN_FILE`. With the toggle off, it reads
`apiToken.existingSecret`.

## Cluster preinstall

```yaml
- kind: helm
  chart: external-secrets/external-secrets
  version: 2.15.0
  release: external-secrets
  namespace: external-secrets
  repo:
    name: external-secrets
    url: "https://charts.external-secrets.io"
  values:
    installCRDs: true
  wait: pods-ready
  wait_timeout: 5m
```

The chart installs the CRDs, the controller, the validating webhook and the
cert-controller. The webhook needs a certificate from the cert-controller.
`wait: pods-ready` holds the product install until the webhook can accept
`SecretStore` and `ExternalSecret` objects.

Product values (`chart-test/fixtures/security/external-secrets-values.yaml`):

```yaml
externalSecrets:
  enabled: true
  refreshInterval: 30s
  remoteRef:
    key: /ledger/api-token
  secretStore:
    create: true
    kind: SecretStore
    fake:
      data:
        - key: /ledger/api-token
          value: htm-fake-ledger-token-6f1c2a9e
```

The value is a synthetic test token. It is not a credential.

## What the probe proves

`chart-test/assertions/external-secrets-live.sh` runs as a `smoke-script`
assert. It does these checks in sequence and stops at the first failure:

1. Calculates the SHA-256 digest of the fixture value for `remoteRef.key`.
2. The `externalsecrets` and `secretstores` CRDs serve `v1`.
3. The ESO controller, webhook and cert-controller Deployments are Available.
4. The release has exactly one `ExternalSecret`. The Helm manifest renders it
   at `external-secrets.io/v1` and renders no `v1beta1` object.
5. The `SecretStore` uses the fake provider and has `Ready=True`.
6. The `ExternalSecret` has `Ready=True`, `status.binding.name` equal to the
   target, and a `syncedResourceVersion`.
7. The target Secret has a controller `ownerReference` to the
   `ExternalSecret` and no Helm release annotation. Its digest equals the
   fixture digest.
8. In every Running product pod, the digest of `$LEDGER_API_TOKEN` and the
   digest of the mounted file equal the fixture digest. The hash is
   calculated inside the pod, so the value does not leave the pod.

The probe never prints, logs or stores a secret value. Evidence goes to
`$ARTIFACTS_DIR/external-secrets-live/`: `digests.txt`,
`externalsecret-status.json`, `secretstore-status.json`,
`target-secret-metadata.json` (key names only) and
`release-api-versions.txt`. The probe creates no cluster objects.

Hermetic tests: `engine/scripts/tests/external-secrets-probe.bats`.

## Variants

| Variant | Scenario file | What it tests |
|---|---|---|
| Fake provider, namespaced store | `security/security-external-secrets-live.yaml` | ESO delivers the fixture value to the product pod |

Not covered yet: `ClusterSecretStore`, value rotation after
`refreshInterval` (pairs with a reloader), `PushSecret`, and real providers.

## Known gotchas

- **`v1beta1` is not served in ESO v2.x.** A chart that renders
  `external-secrets.io/v1beta1` fails at install time with "no matches for
  kind". Render `external-secrets.io/v1`.
- **The webhook rejects objects until it has a certificate.** Install ESO
  with `wait: pods-ready` before the product chart. A product install that
  starts too early fails with a webhook TLS or connection error.
- **The pod waits for the Secret.** Kubelet keeps the pod in
  `ContainerCreating` until ESO creates the target Secret. `helm --wait`
  covers this delay when the store is Ready.
- **Do not render the target Secret in the chart.** With
  `creationPolicy: Owner`, ESO must own the Secret. A Helm-rendered Secret
  with the same name causes an ownership conflict, and the probe fails it.
- **Env vars do not refresh.** ESO updates the Secret after
  `refreshInterval`, but a running pod keeps the old env var value. Use a
  mounted file or a reloader for rotation.
- **Never print values.** Compare digests only, and hash inside the pod.

## References

- [ESO Helm chart](https://artifacthub.io/packages/helm/external-secrets-operator/external-secrets)
- [ESO fake provider](https://external-secrets.io/latest/provider/fake/)
- [ExternalSecret API](https://external-secrets.io/latest/api/externalsecret/)
- [ExternalSecret v1 CRD at v2.15.0](https://github.com/external-secrets/external-secrets/blob/v2.15.0/config/crds/bases/external-secrets.io_externalsecrets.yaml)
