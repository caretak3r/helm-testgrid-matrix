# ExternalDNS — Publish Service Hostnames to DNS

## What

ExternalDNS reads Kubernetes resources (Services, Ingresses, Gateway routes,
`DNSEndpoint` custom resources) and writes matching records to a DNS provider.
A product chart opts in with annotations on its Service:

- `external-dns.alpha.kubernetes.io/hostname` — the name (or comma-separated
  names) to publish.
- `external-dns.alpha.kubernetes.io/ttl` — record TTL in seconds.
- `external-dns.alpha.kubernetes.io/target` — override of the published address.

The TXT registry also writes an ownership record for each name, for example
`a-web.htm.test TXT "heritage=external-dns,external-dns/owner=<txtOwnerId>,external-dns/resource=service/<ns>/<name>"`.
ExternalDNS changes only records that carry its own owner id.

The helm-testgrid-matrix scenario proves that the product Service hostname
becomes a real DNS answer that points at the Service.

## Detection signals

Use this primer when a chart has one or more of these:

- `external-dns.alpha.kubernetes.io/*` annotations in Service, Ingress, or
  Gateway route templates.
- Values keys such as `externalDNS.enabled`, `externalDNS.hostname`, `dns.hostname`.
- A `DNSEndpoint` template (`apiVersion: externaldns.k8s.io/v1alpha1`).
- A dependency on, or docs about, the `external-dns` chart.

## When

| Situation | Decision |
|---|---|
| Chart annotates Services with a hostname | Live scenario with the rfc2136 provider and a BIND fixture |
| Chart renders `DNSEndpoint` objects | Add the DNSEndpoint CRD and `--source=crd`; assert the CRD records |
| Chart only documents DNS, no annotations | Render-level check only; no live scenario |
| Customer uses a cloud provider (Route 53, Cloud DNS, Azure DNS) | Keep rfc2136 in CI; the annotation contract is the same |

## Pinned versions

| Component | Source | Version |
|---|---|---|
| external-dns chart | `https://kubernetes-sigs.github.io/external-dns/` (`external-dns/external-dns`) | 1.24.0 (app v0.24.0) |
| BIND fixture image | `ubuntu/bind9` | `9.20-26.04_stable`, pinned by index digest in the fixture (multi-arch) |
| DNS probe image | `registry.k8s.io/e2e-test-images/jessie-dnsutils` | 1.7 (multi-arch, has `dig`) |

## Cluster preinstall

The reference scenario is
`examples/sample-product-chart/chart-test/scenarios/networking/networking-external-dns-live.yaml`.
It uses the reference product chart `examples/sample-product-chart/integration-charts/external-dns`.

1. `raw_manifest` `chart-test/fixtures/networking/external-dns-bind.yaml`
   (namespace `dns-fixture`): BIND 9, authoritative for zone `htm.test`.
   It accepts dynamic updates only when they are signed with TSIG key
   `externaldns-key` (hmac-sha256). Service `bind` maps port 53 to 5353.
2. `raw_manifest` `chart-test/fixtures/networking/external-dns-tsig.yaml`
   (namespace `external-dns`): Secret `external-dns-rfc2136`, key `tsig-secret`.
3. `helm` `external-dns/external-dns` 1.24.0 with
   `chart-test/fixtures/networking/external-dns-values.yaml`:

```yaml
provider: {name: rfc2136}
sources: [service]
policy: sync
registry: txt
txtOwnerId: htm-network
domainFilters: [htm.test]
interval: 10s
triggerLoopOnEvent: true
env:
  - name: EXTERNAL_DNS_RFC2136_TSIG_SECRET
    valueFrom: {secretKeyRef: {name: external-dns-rfc2136, key: tsig-secret}}
extraArgs:
  - --rfc2136-host=bind.dns-fixture.svc.cluster.local
  - --rfc2136-port=53
  - --rfc2136-zone=htm.test
  - --rfc2136-tsig-keyname=externaldns-key
  - --rfc2136-tsig-secret-alg=hmac-sha256
  - --rfc2136-axfr
  - --publish-internal-services
  - --enable-legacy-annotation-prefix
```

Then install the product with `externalDNS.enabled=true` and
`externalDNS.hostname=web.htm.test`.

## What the probe proves

`chart-test/assertions/external-dns-live.sh` (run by a `smoke-script` assert) is L3:

1. The product Service (label `app.kubernetes.io/instance=<release>`) has the
   `external-dns.alpha.kubernetes.io/hostname` annotation and an IPv4 ClusterIP.
2. The external-dns and BIND Deployments are Available.
3. A probe pod `edns-probe-<random>` runs
   `dig +short +norecurse @bind.dns-fixture.svc.cluster.local <host> A`.
   The answer must be exactly the Service ClusterIP before
   `EXTERNAL_DNS_PROBE_TIMEOUT` (default 180 s) expires.
4. A TXT record at `a-<host>` or `<host>` names owner `htm-network` and
   resource `service/<ns>/<name>`.

The probe writes `services.json`, `dig-a.txt`, `dig-txt.txt`, and
`summary.txt` to `$ARTIFACTS_DIR/external-dns/`. On failure it also writes a
filtered external-dns log excerpt. It deletes the probe pod on exit. It does
not read the TSIG Secret.

Hermetic coverage: `engine/scripts/tests/external-dns-probe.bats`.

## Known gotchas

- **Enable the legacy annotation prefix.** From v0.22.0, ExternalDNS reads
  only `external-dns.kubernetes.io/*` annotations. It ignores
  `external-dns.alpha.kubernetes.io/*` unless you start it with
  `--enable-legacy-annotation-prefix`. Without the flag, the debug log shows
  `No endpoints could be generated from 'service/<ns>/<name>'` and the info log
  shows only `All records are already up to date`. No DNS record is written.
  Most product charts still use the `alpha` keys, so the fixture sets the flag.
- **Limit the BIND worker threads.** named makes its memory size from the
  number of node CPUs. On a kind node with many cores, named is OOMKilled at a
  128Mi limit and the pod goes into CrashLoopBackOff. Start named with `-n 2`.
  external-dns then logs `soft error ... failed to fetch records via AXFR`
  until BIND is Ready.
- **ClusterIP needs `--publish-internal-services`.** Without the flag,
  external-dns ignores ClusterIP Services and nothing is published. For a
  LoadBalancer Service, external-dns publishes the status address instead.
- **Put the TSIG secret in an env var, not in args.** external-dns maps every
  flag to `EXTERNAL_DNS_<FLAG>`. Use `EXTERNAL_DNS_RFC2136_TSIG_SECRET` from a
  `secretKeyRef`. A `--rfc2136-tsig-secret=` arg is visible in the pod spec.
- **`--rfc2136-tsig-axfr` is deprecated.** Use `--rfc2136-axfr`. The zone must
  allow AXFR for the TSIG key, or external-dns cannot read current records and
  creates duplicates or fails.
- **`policy` is required** by the 1.24 chart schema.
- **The chart has no DNSEndpoint CRD.** Apply the CRD from the external-dns
  repository before you enable `--source=crd`.
- **ISC `internetsystemsconsortium/bind9` is amd64 only.** On arm64 hosts use
  `ubuntu/bind9`. That image runs as UID 584792 with no shell: named listens on
  5353, and an init container copies the zone file into a writable `emptyDir`
  because named writes its journal next to the zone file.
- **Cluster DNS does not resolve the test zone.** CoreDNS does not forward
  `htm.test`. Query the BIND Service directly with `dig @server`.
- **TXT record names changed across releases.** Current releases write
  `a-<host>` (record-type prefix). Older releases wrote the TXT on `<host>`.
  The probe accepts both.
- **The fixture TSIG key is public test data.** Never reuse it outside kind.

## References

- https://kubernetes-sigs.github.io/external-dns/
- https://github.com/kubernetes-sigs/external-dns/blob/master/docs/tutorials/rfc2136.md
- https://github.com/kubernetes-sigs/external-dns/blob/master/docs/annotations/annotations.md
