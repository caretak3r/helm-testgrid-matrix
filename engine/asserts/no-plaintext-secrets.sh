#!/usr/bin/env bash
# DEPTH: L0
# Assert: no-plaintext-secrets — the product values, the extra fixture files and
# the rendered chart carry no plaintext secret. A secret that a Secret Store
# integration (ESO, Secrets Store CSI) delivers must never sit in the chart.
# Static: it runs `helm template`; it needs no cluster, so KUBE_CONTEXT is unused.
#
# Example:
#   {type: no-plaintext-secrets, files: [chart-test/fixtures/x.yaml],
#    allow: [auth.password], allow_secrets: [tls-dummy]}
#
# Scanned: product.values files, product.set, each `files` entry (YAML/JSON
# structurally, any other file for PEM blocks only), and the
# helm template output with the same values and set.
# A finding is any of:
#   private-key-block  a PEM or PGP "PRIVATE KEY" block in any scanned text, or a
#                      scalar that is the base64 of such a block (a values tls.key)
#   secret-data        a rendered kind Secret with data or stringData
#   url-password       a scalar with a URL that carries a password,
#                      scheme://user:pass@host (a DSN); $VAR, <placeholder> and
#                      {{ template }} passwords are references, not findings
#   literal-secret     a key whose last word is password, passwd, passphrase,
#                      token, secret or credential(s), or that ends in apikey,
#                      accesskey, privatekey or secretkey (secretKey, jwtSecretKey),
#                      with a non-empty literal value; also an env entry
#                      {name: <such a key>, value: <literal>}.
#                      These name a Secret, not a value, and are no finding:
#                      keys that start with "existing"; a key of the form
#                      <password|token|credential|apiKey|...>Secret (passwordSecret:
#                      my-secret); a *secretKey next to a name, remoteRef,
#                      existingSecret, secretName or mountPath key when its value
#                      is a key NAME (the key inside a Secret: 1-64 characters of
#                      A-Z a-z 0-9 . _ -, and not a token: a UUID; a value of
#                      a known token shape (ghp_/gho_/ghu_/ghs_/ghr_, github_pat_,
#                      sk_|rk_|pk_ live|test_, xox[abprs]-, glpat-, AKIA/ASIA + 16);
#                      a value of 20+ characters in which fewer than 40% of the letters and
#                      digits belong to words: a digit never does. A word is a segment
#                      (split on separators, digits and camelCase) that is in the embedded
#                      vocabulary of secret, infrastructure and vendor words (3+ letters), or
#                      that holds vocabulary words of 4+ letters (sonarqubejdbcpassword), or that
#                      reads as a word (4+ letters, 70% of its letter pairs among the 250 most
#                      common English pairs). Random text has no such segments; a name does);
#                      a value like <REPLACE_WITH_X> (a placeholder).
#                      Known limit: a random token of fewer than 20 characters; a random
#                      token that reads as words (a passphrase of real words; measured on
#                      3000 random 20-40 character tokens: about 1 in 400 of lowercase
#                      letters, 1 in 750 of letters and digits); a secret padded with real
#                      words up to 40% of its length; a key name of 20+ characters of which
#                      over 60% is an unlisted, unpronounceable word (add the word to the
#                      vocabulary below, or allow the path).
# `allow` lists finding paths (as printed in FINDING lines). An entry without "*"
# must match the whole path. "*" matches any run of characters, dots included:
# `Deployment/shop:*` allows every finding of that object, `auth.*` every key under auth.
# `allow_secrets` lists exact rendered Secret names. Finding lines name the place,
# never the value.
# The check FAILs when the chart renders no document, so an empty chart cannot pass.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./lib/assert-helpers.sh
source "$SCRIPT_DIR/lib/assert-helpers.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

tmp=$(mktemp -d)
cleanup() {
  local rc=$?
  rm -rf "$tmp"
  if (( rc != 0 )); then echo "ASSERTION_RESULT: FAIL"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

SCENARIO="$1"
IDX="$2"
[[ $IDX =~ ^[0-9]+$ ]] || fail "invalid assertion index"
config=$(yq -o=json ".asserts[$IDX]" "$SCENARIO")
allow=$(jq -c '(.allow // []) | if type == "array" then . else error("allow must be a list") end' <<< "$config") ||
  fail "allow must be a list of finding paths"
allow_secrets=$(jq -c '(.allow_secrets // []) | if type == "array" then . else error("allow_secrets must be a list") end' <<< "$config") ||
  fail "allow_secrets must be a list of Secret names"
project="${PROJECT_DIR:-$PWD}"

# jq filter: one JSON document in, {leaves, findings} out. Values never leave jq.
read -r -d '' FILTER <<'JQ' || true
def words: gsub("(?<a>[a-z0-9])(?<b>[A-Z])"; "\(.a) \(.b)") | ascii_downcase | [scan("[a-z0-9]+")];
def tokenshape: test("^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$")
  or test("^(gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}|[spr]k_(live|test)_[A-Za-z0-9]{16,}|xox[abprs]-[A-Za-z0-9-]{10,}|glpat-[A-Za-z0-9_-]{20,}|(AKIA|ASIA)[0-9A-Z]{16})$");
def camelwords: [scan("[A-Z]+(?![a-z])|[A-Z]?[a-z]+")];
def commonpairs: " ab ac ad ae ag ai ak al am an ap ar as at au av ay ba be bi bl bo br bu ca cc ce ch ci ck cl co cr ct cu cy da de di dl do dr du ea eb ec ed ee ef eg ei el em en eo ep er es et eu ev ew ex fa fe ff fi fl fo fr fu ga ge gh gi gl gn go gr gu gy ha he hi ho hr ht hu hy ia ib ic id ie if ig ik il im in io ip ir is it iu iv iz ka ke ki la ld le li ll lo lt lu ly ma mb me mi mm mo mp mu my na nc nd ne nf ng ni nn no np ns nt nu oa ob oc od oe of og oi ol om on oo op or os ot ou ov ow pa pe ph pi pl po pp pr ps pt pu py qu ra rb rc rd re rg rh ri rl rm rn ro rp rr rs rt ru ry sa sc se sh si sl sm sn so sp ss st su sy ta te th ti tl to tr ts tt tu ty ua ub uc ud ue ug ui ul um un up ur us ut va ve vi vo wa we wi wo ya yc yl ym yn yp yr ys yt za ze ";
# Words of 3+ letters that can sit in a key name, longest first (the substring pass takes the longest word first).
def vocab: "dockerconfigjson authentication administrator authorization configuration elasticsearch
opentelemetry sealedsecrets alertmanager certificates digitalocean dockerconfig notification
application artifactory certificate certmanager credentials externaldns letsencrypt phabricator
replication additional ambassador annotation clickhouse cloudflare confluence connection controller
credential crossplane decryption deployment encryption gatekeeper jupyterhub kubeconfig kubernetes
mattermost metricbeat monitoring opensearch passphrase postgresql privatekey prometheus repository
rocketchat truststore accesskey authentik authority bitbucket bootstrap cassandra cockroach
collector concourse couchbase dashboard discourse dockerhub fluentbit generated jetstream memcached
namespace nextcloud openshift pagerduty pgbouncer principal publickey reference secretkey signature
sonarqube spinnaker sqlserver superuser tailscale telemetry terraform timescale wireguard wordpress
workflows zookeeper alerting atlantis audience authelia cloudsql database disabled emissary endpoint
existing external filebeat hostname htpasswd identity influxdb internal kerberos keycloak keystore
kubeflow logstash longhorn metabase newrelic openldap operator opsgenie optional owncloud passcode
password portworx postgres promtail provider rabbitmq receiver recovery registry required rollouts
selector sendgrid sessions snapshot sonatype superset template userinfo username webhooks account
airflow alibaba ansible archive cluster connect content contour cookies coredns couchdb dagster
datadog decrypt default discord dovecot elastic enabled encrypt flannel fluentd freeipa gateway
grafana graylog haproxy headers hetzner ingress initial jenkins jupyter keyring kubectl kyverno
licence license linkerd logging mailgun manager mariadb message metallb metrics mongodb openebs
openvpn patroni percona postfix postgis prefect primary private rancher replica restore secrets
service session sidecar signing standby storage subject tracing traefik unbound vagrant version
webhook workers zitadel access agents amazon apikey arango argocd backup bamboo bearer broker bucket
bundle calico celery cilium cipher client common config consul cookie cortex crypto custom deploy
digest docker drupal erlang events flower fluent fluxcd galera gerrit github gitlab global google
gossip hadoop harbor header issuer jaeger joomla keytab kibana kratos linode mlflow notify oracle
passwd pgpool pihole policy presto public pulsar pulumi redash remote restic router runner schema
scylla sealed secret seldon sentry server shared signer spiffe splunk sqlite stream syslog tekton
tenant thanos tokens tunnel valkey values vector velero volume worker zipkin admin agent alert authn
authz azure basic beats cache caddy certs chain chart claim cloud creds crowd drone druid entry
envoy event extra falco field flink ghost gitea hosts https hydra index istio kafka keydb known
kopia label login logon mimir minio mongo mount mssql mysql names nexus nginx nomad oauth pgsql
pinot plain proxy queue realm redis relay samba scope scram slack sonar spark spire store super
table teams tempo token topic trino trivy trust users value vault weave zulip acme amqp argo auth
base beam bind blob body ceph cert cred cron csrf dask data dump etcd file flux ghcr gogs grpc hdfs
helm hive host http imap jaas jdbc jira jobs json jwks keys kind kong kube ldap loki mail mesh mode
mqtt mtls name nats nifi nkey node odbc oidc okta otel pair pass path pkcs psql quay rbac repo role
rook root saml sasl seed sftp sign smtp sops task text toml type user xsrf yaml acr api app aws bot
cer crt csi dex dns dsn ecr eso ftp gcp gcr gcs jks job jwk jwt key kms krb oci okd opa ory pem pfx
pod pop pwd ray rds ref ssh ssl tcp tls udp uri url"
  | [scan("[a-z]+")];
def pronounceable: length >= 4 and ([range(0; length - 1) as $i | .[$i:$i + 2] | . as $p
  | select(commonpairs | contains(" " + $p + " "))] | length) * 10 >= 7 * (length - 1);
def wordletters($v):
  . as $s
  | if length >= 3 and any($v[]; . == $s) then length
  elif pronounceable then length
  else reduce ($v[] | select(length >= 4)) as $w ({s: ., n: 0};
         .n += (([.s | match($w; "g")] | length) * ($w | length)) | .s |= gsub($w; "#")) | .n end;
def readable:
  vocab as $v
  | ([scan("[A-Za-z]+") | camelwords[] | ascii_downcase | wordletters($v)] | add // 0) * 5
    >= 2 * ([scan("[A-Za-z0-9]")] | length);
def keyname: type == "string" and length <= 64 and test("^[A-Za-z0-9._-]+$")
  and (tokenshape | not) and (length < 20 or readable);
def sensitive($sib; $v):
  words as $w
  | ($w | length) > 0 and ($w[0] != "existing")
    and ((($w[-1] | IN("password", "passwd", "passphrase", "token", "secret", "credential", "credentials"))
          and (($w[-1] != "secret") or (($w[:-1] | join("")) | test("(password|passwd|passphrase|token|credentials?|apikey|privatekey|accesskey)$") | not)))
      or (($w | length) >= 2 and (($w[-2:] | join("")) | IN("apikey", "privatekey", "accesskey")))
      or (($w | length) >= 2 and $w[-2:] == ["secret", "key"]
          and ((($sib | keys) | any(IN("name", "remoteRef", "existingSecret", "secretName", "mountPath"))
                and ($v | keyname)) | not)));
def literal:
  (type == "string" and length > 0 and (startswith("{{") | not) and (test("^<[^<>]+>$") | not)) or type == "number";
def urlpw: type == "string" and test("[A-Za-z][A-Za-z0-9+.-]*://[^/\\s:@]*:(?![$<{])[^/\\s@]+@");
def b64key: type == "string" and test("^LS0tLS1CRUdJ")
  and (try (@base64d | test("-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY( BLOCK)?-----")) catch false);
def dot: map(tostring) | join(".");
def walk_doc($src; $prefix):
  . as $doc
  | ([paths(scalars) | . as $p | ($doc | getpath($p)) as $v
      | select((($p[-1] | type) == "string") and ($v | literal)
          and ($p[-1] | sensitive(($doc | getpath($p[:-1])) | if type == "object" then . else {} end; $v)))]
      | map({src: $src, path: ($prefix + dot), rule: "literal-secret"})) as $keys
  | ([.. | objects | select((.name | type) == "string" and (. as $o | .name | sensitive({}; $o.value)) and (.value | literal))]
      | map({src: $src, path: ($prefix + "env:" + .name), rule: "literal-secret"})) as $envs
  | ([paths(scalars) | . as $p | select(($doc | getpath($p)) | urlpw)]
      | map({src: $src, path: ($prefix + dot), rule: "url-password"})) as $urls
  | ([paths(scalars) | . as $p | select(($doc | getpath($p)) | b64key)]
      | map({src: $src, path: ($prefix + dot), rule: "private-key-block"})) as $b64
  | $keys + $envs + $urls + $b64;
select(type == "object")
| (if .kind == "Secret" and (.apiVersion | type) == "string" then
     {leaves: 1,
      findings: (if (((.data // {}) | length) > 0 or ((.stringData // {}) | length) > 0)
                    and ((.metadata.name // "") as $n | $secrets | index($n) | not)
                 then [{src: $src, path: ("Secret/" + (.metadata.name // "?")), rule: "secret-data"}] else [] end)}
   else
     {leaves: ([paths(scalars)] | length),
      findings: walk_doc($src; (if has("kind") then (.kind + "/" + (.metadata.name // "?") + ":") else "" end))}
   end)
JQ

files_scanned=0
rendered_docs=0
leaves=0
: > "$tmp/findings"

scan_stream() { # <label> <file> <json|yaml|text>
  local label=$1 file=$2 kind=$3 out
  if grep -Eq -- '-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY( BLOCK)?-----' "$file"; then
    jq -nc --arg s "$label" '{src: $s, path: "(text)", rule: "private-key-block"}' >> "$tmp/findings"
  fi
  if [[ $kind == text ]]; then
    leaves=$((leaves + 1))
    return
  fi
  if [[ $kind == yaml ]]; then
    out=$(yq -o=json -I0 '.' "$file") || fail "cannot parse $label"
  else
    out=$(cat "$file")
  fi
  out=$(jq -c --arg src "$label" --argjson secrets "$allow_secrets" "$FILTER" <<< "$out") ||
    fail "cannot scan $label"
  [[ -n $out ]] || fail "$label holds no YAML document"
  jq -c '.findings[]' <<< "$out" >> "$tmp/findings"
  leaves=$((leaves + $(jq -s 'map(.leaves) | add' <<< "$out")))
}

while IFS= read -r vf; do
  [[ -n $vf ]] || continue
  [[ -f $vf ]] || fail "values file not found: $vf"
  scan_stream "values:${vf#"$project"/}" "$vf" yaml
  files_scanned=$((files_scanned + 1))
done < <(product_values_files "$SCENARIO")

yq -o=json '.product.set // {}' "$SCENARIO" > "$tmp/set.json"
if [[ $(jq 'length' "$tmp/set.json") -gt 0 ]]; then
  scan_stream "scenario:product.set" "$tmp/set.json" json
  files_scanned=$((files_scanned + 1))
fi

while IFS= read -r extra; do
  [[ -n $extra ]] || continue
  [[ $extra == /* ]] || extra="$project/$extra"
  [[ -f $extra ]] || fail "listed file not found: $extra"
  case "$extra" in
    *.yaml | *.yml | *.json) kind=yaml ;;
    *) kind=text ;; # PEM and other non-YAML files: scan the raw text only
  esac
  scan_stream "file:${extra#"$project"/}" "$extra" "$kind"
  files_scanned=$((files_scanned + 1))
done < <(jq -r '.files // [] | .[]' <<< "$config")

# Render the chart with the scenario values; the rendered text is the real input of the cluster.
chart=$(yq '.product.chart' "$SCENARIO")
release=${RELEASE:-$(yq '.product.release' "$SCENARIO")}
product_ns=${NAMESPACE:-$(yq '.product.namespace' "$SCENARIO")}
[[ $chart != null && -n $chart ]] || fail "product.chart is required"
case "$chart" in oci://* | /*) ;; *) chart="$project/$chart" ;; esac
helm_args=(template "$release" "$chart" -n "$product_ns")
while IFS= read -r vf; do
  [[ -n $vf ]] && helm_args+=(-f "$vf")
done < <(product_values_files "$SCENARIO")
while IFS= read -r kv; do
  [[ -n $kv ]] && helm_args+=(--set "$kv")
done < <(jq -r 'to_entries[] | "\(.key)=\(.value)"' "$tmp/set.json")
helm "${helm_args[@]}" > "$tmp/rendered.yaml" 2> "$tmp/helm.err" ||
  fail "helm template failed: $(head -c 300 "$tmp/helm.err")"
rendered_docs=$(count_rendered_docs "$tmp/rendered.yaml")
[[ $rendered_docs -gt 0 ]] || fail "helm template rendered no document"
scan_stream "rendered" "$tmp/rendered.yaml" yaml

# Apply the allowlist, then report.
# An allow entry is an exact path, or a glob where "*" matches any run of characters.
jq -s -c --argjson allow "$allow" '
  def globre: split("*") | map(gsub("(?<c>[^A-Za-z0-9_])"; "\\\(.c)")) | join(".*");
  map(select((.path as $p | $allow | any(. as $g | $p | test("^" + ($g | globre) + "$"))) | not))' "$tmp/findings" > "$tmp/kept"
count=$(jq 'length' "$tmp/kept")
if [[ $count -gt 0 ]]; then
  jq -r '.[] | "FINDING: [\(.rule)] \(.src) \(.path)"' "$tmp/kept" >&2
  fail "$count plaintext secret finding(s); move the value to a Secret store or allow the path"
fi

jq -nc --argjson files "$files_scanned" --argjson docs "$rendered_docs" --argjson leaves "$leaves" \
  '{files_scanned: $files, rendered_docs: $docs, values_scanned: $leaves, findings: 0}' |
  sed 's/^/ASSERTION_DETAIL: /'
echo "ASSERTION_RESULT: PASS"
