#!/usr/bin/env bats
# no-plaintext-secrets runs real `helm template` on a small chart. It needs helm and yq, no cluster.
# ASSERTS_DIR points the suite at a mutated copy of engine/asserts (mutation runs).

setup() {
  ASSERTS="${ASSERTS_DIR:-$(cd "$BATS_TEST_DIRNAME/.." && pwd)}"
  export PROJECT_DIR="$BATS_TEST_TMPDIR"
  D="$BATS_TEST_TMPDIR"
  mkdir -p "$D/chart/templates"
  cat > "$D/chart/Chart.yaml" <<'YAML'
apiVersion: v2
name: shop
version: 0.1.0
YAML
  cat > "$D/chart/templates/app.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: shop}
spec:
  selector: {matchLabels: {app: shop}}
  template:
    metadata: {labels: {app: shop}}
    spec:
      containers:
        - name: app
          image: busybox
          env:
            - name: TOKEN_FILE
              value: /etc/shop/token
            - name: DB_PASSWORD
              valueFrom: {secretKeyRef: {name: {{ .Values.existingSecret | default "db" }}, key: password}}
            {{- if .Values.dbPass }}
            - name: DB_TOKEN
              value: {{ .Values.dbPass | quote }}
            {{- end }}
YAML
  cat > "$D/chart/templates/secret.yaml" <<'YAML'
{{- if .Values.paintName }}
apiVersion: v1
kind: Secret
metadata: {name: {{ .Values.paintName }}}
{{- if .Values.emptyData }}
data: {}
{{- else if .Values.b64Data }}
data: {color: Ymx1ZQ==}
{{- else }}
stringData: {color: blue}
{{- end }}
{{- end }}
YAML
  echo 'replicas: 1' > "$D/values.yaml"
}

# scenario [assert-yaml-lines...] — the first assert is no-plaintext-secrets plus the given lines.
scenario() {
  cat > "$D/scenario.yaml" <<YAML
id: t
cluster: {provider: kind}
product:
  chart: chart
  release: shop
  namespace: test
  values: values.yaml
${SET:+  set: $SET}
asserts:
  - type: no-plaintext-secrets
$(printf '    %s\n' "$@")
YAML
}

run_assert() { run bash "$ASSERTS/no-plaintext-secrets.sh" "$D/scenario.yaml" 0; }

@test "clean chart passes and reports what it scanned" {
  scenario
  run_assert
  [ "$status" -eq 0 ]
  [[ $output == *'ASSERTION_RESULT: PASS'* ]]
  [[ $output == *'"findings":0'* ]]
  [[ $output == *'"rendered_docs":1'* ]]
}

@test "a literal password in the values file fails and names the path, not the value" {
  printf 'auth:\n  password: hunter2-plain\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'FINDING: [literal-secret] values:values.yaml auth.password'* ]]
  [[ $output == *'ASSERTION_RESULT: FAIL'* ]]
  [[ $output != *hunter2* ]]
}

@test "camelCase token and apiKey keys are caught" {
  printf 'apiToken: aaa\nsvc:\n  apiKey: bbb\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'values.yaml apiToken'* ]]
  [[ $output == *'values.yaml svc.apiKey'* ]]
}

@test "a literal secret in product.set fails" {
  SET='{adminPassword: s3cr3t-set}' scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'FINDING: [literal-secret] scenario:product.set adminPassword'* ]]
  [[ $output != *s3cr3t* ]]
}

@test "a rendered env entry with a secret name and a literal value fails" {
  # dbPass is not a secret-looking key, so only the rendered Deployment shows the problem.
  printf 'dbPass: plain-db-value\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'FINDING: [literal-secret] rendered Deployment/shop:env:DB_TOKEN'* ]]
  [[ $output != *plain-db-value* ]]
}

@test "a rendered Secret with data fails; allow_secrets accepts it by name" {
  printf 'paintName: paint\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'FINDING: [secret-data] rendered Secret/paint'* ]]
  scenario 'allow_secrets: [paint]'
  run_assert
  [ "$status" -eq 0 ]
}

@test "a rendered Secret with base64 data fails too" {
  printf 'paintName: paint\nb64Data: true\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'FINDING: [secret-data] rendered Secret/paint'* ]]
  [[ $output != *Ymx1ZQ* ]]
}

@test "a rendered Secret with no data is not a finding" {
  printf 'paintName: paint\nemptyData: true\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -eq 0 ]
}

@test "a PEM private key in a listed file fails; a certificate does not" {
  printf -- '-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n' > "$D/cert.pem"
  printf 'k: |\n  -----BEGIN RSA PRIVATE KEY-----\n  MIIB\n  -----END RSA PRIVATE KEY-----\n' > "$D/key.yaml"
  scenario 'files: [cert.pem]'
  run_assert
  [ "$status" -eq 0 ]
  scenario 'files: [key.yaml]'
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'FINDING: [private-key-block] file:key.yaml (text)'* ]]
  [[ $output != *MIIB* ]]
}

@test "a private key in the values file fails" {
  printf 'tls:\n  blob: |\n    -----BEGIN PRIVATE KEY-----\n    AAAA\n    -----END PRIVATE KEY-----\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'[private-key-block] values:values.yaml'* ]]
}

@test "allow accepts an exact finding path and nothing broader" {
  printf 'auth:\n  password: x1\n  token: x2\n' >> "$D/values.yaml"
  scenario 'allow: [auth.password]'
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'values:values.yaml auth.token'* ]]
  [[ $output != *'auth.password'* ]]
  scenario 'allow: [auth.password, auth.token]'
  run_assert
  [ "$status" -eq 0 ]
}

@test "secret references and file paths are not findings" {
  cat >> "$D/values.yaml" <<'YAML'
existingSecret: db-creds
apiToken:
  secretKey: api-token
  mountPath: /etc/secrets
tokenFile: /etc/shop/token
password: ""
secretsEnabled: true
tokenRef: {name: x}
YAML
  scenario
  run_assert
  [ "$status" -eq 0 ]
}

@test "an empty chart cannot pass" {
  rm "$D/chart/templates/"*.yaml
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'helm template rendered no document'* ]]
}

@test "a helm template failure fails" {
  printf 'broken: {{ \n' > "$D/chart/templates/bad.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'helm template failed'* ]]
}

@test "a missing listed file fails" {
  scenario 'files: [nope.yaml]'
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'listed file not found'* ]]
}

@test "a bad allow type fails closed" {
  scenario 'allow: nope'
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'allow must be a list'* ]]
}

@test "secretAccessKey, accessKey and a lone secretKey literal fail; secretKey beside a reference does not" {
  cat >> "$D/values.yaml" <<'YAML'
s3:
  accessKey: AKIAEXAMPLE
  secretAccessKey: wJalrXUtnFEMI
minio:
  secretKey: hunter22
eso:
  data:
    - secretKey: db-pass
      remoteRef: {key: prod/db}
    - secretKey: cert
      name: tls-cert
YAML
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'values:values.yaml s3.accessKey'* ]]
  [[ $output == *'values:values.yaml s3.secretAccessKey'* ]]
  [[ $output == *'values:values.yaml minio.secretKey'* ]]
  [[ $output != *'eso.data'* ]]
  [[ $output != *hunter22* && $output != *wJalr* ]]
}

@test "a SECRET_KEY env entry with a literal value fails" {
  printf 'dbPass: x\n' >> "$D/values.yaml"
  sed -i.bak 's/DB_TOKEN/SECRET_KEY/' "$D/chart/templates/app.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'env:SECRET_KEY'* ]]
}

@test "a base64 private key in the values file fails; a base64 certificate does not" {
  key=$(printf -- '-----BEGIN RSA PRIVATE KEY-----\nMIIB\n-----END RSA PRIVATE KEY-----\n' | base64 | tr -d '\n')
  crt=$(printf -- '-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n' | base64 | tr -d '\n')
  printf 'tls:\n  crt: %s\n' "$crt" >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -eq 0 ]
  printf '  key: %s\n' "$key" >> "$D/values.yaml"
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'[private-key-block] values:values.yaml tls.key'* ]]
  [[ $output != *"$key"* ]]
}

@test "a base64 private key in product.set fails" {
  key=$(printf -- '-----BEGIN PRIVATE KEY-----\nMIIB\n' | base64 | tr -d '\n')
  SET="{tlsKey: $key}"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'[private-key-block] scenario:product.set tlsKey'* ]]
}

@test "a PGP private key block fails" {
  printf 'k: |\n  -----BEGIN PGP PRIVATE KEY BLOCK-----\n  xcA\n  -----END PGP PRIVATE KEY BLOCK-----\n' > "$D/pgp.yaml"
  printf -- '-----BEGIN PGP PUBLIC KEY BLOCK-----\nxsA\n' > "$D/pub.asc"
  scenario 'files: [pub.asc]'
  run_assert
  [ "$status" -eq 0 ]
  scenario 'files: [pgp.yaml]'
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'[private-key-block] file:pgp.yaml (text)'* ]]
}

@test "a URL password fails; references and password-less URLs do not" {
  cat >> "$D/values.yaml" <<'YAML'
db:
  dsn: postgres://app:s3cr3t@db.local:5432/shop
cache:
  url: redis://:hunter22@redis:6379
ok:
  a: postgres://app:${DB_PASS}@db.local/shop
  b: postgres://app:<REPLACE_WITH_PASS>@db.local/shop
  c: https://example.com:8443/path@x
  d: https://user@example.com/repo.git
  e: postgres://app:{{ .Values.pass }}@db.local/shop
YAML
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'[url-password] values:values.yaml db.dsn'* ]]
  [[ $output == *'[url-password] values:values.yaml cache.url'* ]]
  [[ $output != *'ok.'* ]]
  [[ $output != *s3cr3t* && $output != *hunter22* ]]
}

@test "a URL password in a rendered env value fails" {
  printf 'dbPass: postgres://app:s3cr3t@db/shop\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'[url-password] rendered Deployment/shop:'* ]]
}

@test "a reference to a Secret is not a value: passwordSecret, tokenSecret, apiKeySecretName, SecretRef" {
  cat >> "$D/values.yaml" <<'YAML'
db:
  passwordSecret: db-creds
  tokenSecret: api-creds
  apiKeySecretName: api-creds
  credentialsSecret: cloud-creds
  adminPasswordSecretRef: {name: x, key: pw}
  apiKeySecret: api-creds
YAML
  scenario
  run_assert
  [ "$status" -eq 0 ]
}

@test "a bare or client secret literal still fails" {
  printf 'oauth:\n  clientSecret: abc\n  jwtSecret: def\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'oauth.clientSecret'* && $output == *'oauth.jwtSecret'* ]]
}

@test "an angle-bracket placeholder is not a literal; a half placeholder is" {
  cat >> "$D/values.yaml" <<'YAML'
auth:
  password: <REPLACE_WITH_PASSWORD>
  token: "<change-me>"
  apiKey: pre<x>
YAML
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'auth.apiKey'* ]]
  [[ $output != *'auth.password'* && $output != *'auth.token'* ]]
}

@test "an allow glob matches any run of characters and nothing outside it" {
  printf 'auth:\n  password: x1\n  token: x2\nother:\n  token: x3\n' >> "$D/values.yaml"
  scenario 'allow: ["auth.*"]'
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'other.token'* && $output != *'auth.'* ]]
  scenario 'allow: ["auth.*", "other.t*n"]'
  run_assert
  [ "$status" -eq 0 ]
  scenario 'allow: ["auth.pass*", "other.tok"]'
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'auth.token'* && $output == *'other.token'* && $output != *'auth.password'* ]]
}

@test "an allow glob treats regex characters in the path as plain text" {
  printf 'a:\n  password: x1\nb:\n  password: x2\nc_password: x3\n' >> "$D/values.yaml"
  scenario 'allow: ["a.p+*", "b.(password)", "c.password"]'
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'a.password'* && $output == *'b.password'* && $output == *'c_password'* ]]
}

@test "an allow glob on a rendered object path accepts a Secret finding set" {
  printf 'dbPass: x\n' >> "$D/values.yaml"
  scenario 'allow: ["Deployment/shop:*"]'
  run_assert
  [ "$status" -eq 0 ]
}

@test "a *SecretKey literal fails (jwtSecretKey, adminSecretKey, a number); existing* and a key name beside a reference do not" {
  cat >> "$D/values.yaml" <<'YAML'
auth:
  jwtSecretKey: hunter22
  adminSecretKey: 12345
  s3SecretKey: abc
YAML
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'values:values.yaml auth.jwtSecretKey'* ]]
  [[ $output == *'values:values.yaml auth.adminSecretKey'* ]]
  [[ $output == *'values:values.yaml auth.s3SecretKey'* ]]
  [[ $output != *hunter22* ]]
  printf 'jwt:\n  jwtSecretKey: jwt-key\n  name: jwt-creds\n  existingSecretKey: hunter22\n' > "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -eq 0 ]
}

@test "secretKey is a reference beside each of name, remoteRef, existingSecret, secretName, mountPath" {
  for sib in name remoteRef existingSecret secretName mountPath; do
    printf 'eso:\n  secretKey: db-pass\n  %s: x\n' "$sib" > "$D/values.yaml"
    scenario
    run_assert
    [ "$status" -eq 0 ] || { echo "$sib: $output"; false; }
  done
}

@test "secretKey beside a reference passes only for a key name: identifier, up to 64 characters, no token" {
  for ok in password ca.crt tls_key-1 AdminPassword abcdefghi0123456789 tls-ca-bundle-v2-certificate.crt \
    "$(printf 'key-%.0s' {1..16})" databaseAdminPasswordSecretKey adminPasswordSecretKeyRef XMLHttpRequestPasswordReferenceKey \
    ADMINPASSWORDSECRETKEYNAMEFIELD dbUserPwSecretKeyRefName dbPwRefIdKey sk_live_key ghp_token xoxb-key; do
    printf 'eso:\n  secretKey: "%s"\n  name: x\n' "$ok" > "$D/values.yaml"
    scenario
    run_assert
    [ "$status" -eq 0 ] || { echo "$ok: $output"; false; }
  done
  for bad in wJalrXUtnFEMIK7MDENGbPxRfiCYEXAMPLEKEY abcdefghij0123456789 12345678901234567890 \
    "dGVzdC1zZWNyZXQ=" "a/b" "wJalr+XUtnFEM" "a b" "$(printf 'key-%.0s' {1..16})b" \
    123e4567-e89b-12d3-a456-426614174000 ghp_aBcDeFgHiJkLmNoPqRsTuVwXyZaBcDeFgHiJ gho_aBcDeFgHiJkLmNoPqRsTuVwXyZaBcDeFgHiJ \
    github_pat_aBcDeFgHiJkLmNoPqRsTuV_aBcDeFgHiJkLmNoPqRsTuVwXyZ "sk_$(echo live)_aBcDeFgHiJkLmNoPqRsTuVwX" sk_test_aBcDeFgHiJkLmNoPq \
    xoxb-aBcDeFgHiJ-kLmNoPqRsT xoxp-aBcDeFgHiJ-kLmNoPqRsT glpat-aBcDeFgHiJkLmNoPqRsTuV AKIAABCDEFGHIJKLMNOP ASIAABCDEFGHIJKLMNOP \
    kQzPwXbNrTvLmYcHdGsJfAeU kQzPwXbNrTvLmYcHdGsJfAeUoIuYtR kQZPwXBNrTVLmYCHdGSJfAeU \
    kQzPwXbNrTvLmYcHdGsJ kQzPwXb_NrTvLmY-cHdGsJfAeU Xk_pQzLmNv-TrWbYcHdGsJ Zq7_xKp-mW3vLn9TrB2yHd \
    qzxkwvbnmtrplgfhdjscz QZXKWVBNMTRPLGFHDJSCZXVB abcdefghijklmnopqrstuvwx xkqzvbnm_wjtrplgf_hdjscz tqzk-wxvb-nmtr-plgf-hdjs \
    KqzPwxBnrtvLmycHdgsjfaeuOIUytre qzxkwvbnmtrplgfhdjsc aBeBiBoBuBaBeBiBoBuB deadbeef-cafe-0123-4567-89ab; do
    printf 'eso:\n  secretKey: "%s"\n  name: x\n' "$bad" > "$D/values.yaml"
    scenario
    run_assert
    [ "$status" -ne 0 ] || { echo "$bad passed"; false; }
    [[ $output == *'values:values.yaml eso.secretKey'* ]]
    [[ $output != *"$bad"* ]]
  done
  # A bare number is a number type, not a key name.
  printf 'eso:\n  secretKey: 7\n  name: x\n' > "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'values:values.yaml eso.secretKey'* ]]
}

@test "secretKey beside a reference: 49 realistic camelCase, snake_case and kebab-case key names pass" {
  while IFS= read -r ok; do
    printf 'eso:\n  secretKey: "%s"\n  name: x\n' "$ok" > "$D/values.yaml"
    scenario
    run_assert
    [ "$status" -eq 0 ] || { echo "$ok: $output"; false; }
  done <<'NAMES'
databasePasswordKey
api-token-secret-name
tls_private_key_data
adminPasswordSecretKeyName
postgres-superuser-password-key
redis_auth_token_secret_key
oauth2-client-secret-key-name
githubAppPrivateKeyPemFile
keycloak-admin-credentials-secret
smtp_relay_password_reference
ldap-bind-dn-password-key
rootCaCertificateBundleKey
jwt_signing_private_key_pem
s3-access-key-id-secret-ref
encryptionKeyReferenceName
webhook-signing-token-key-name
kubeconfig-service-account-token-key
ca-bundle-trust-anchors.pem
client_certificate_private_key_data
image-pull-secret-dockerconfigjson-key
basic-auth-htpasswd-file-key
mongodb_root_user_password_key
rabbitmq-erlang-cookie-secret-key
grafanaAdminPasswordKey
harborRegistryCredentialsKey
cloudflareApiTokenKeyName
datadogApiKeySecretKey
sentryDsnSecretKeyName
newrelic-license-key-secret
opensearchAdminPasswordKey
elasticsearchKeystorePasswordKey
kafka-sasl-jaas-config-key
zookeeper_digest_password_key
consul-gossip-encryption-key-name
nats-nkey-seed-secret-key
minio-root-password-key-name
argocd-repo-creds-ssh-private-key
flux-deploy-key-known-hosts
traefik-dashboard-basicauth-users
istio-ca-root-cert-pem-key
cert-manager-acme-account-key
spire-server-upstream-ca-key
externalDnsCloudflareTokenKey
velero-cloud-credentials-key
ingress_tls_certificate_chain
DATABASE_ADMIN_PASSWORD_SECRET_KEY
AWS_SECRET_ACCESS_KEY_SECRET_NAME
prometheus-remote-write-bearer-token
slack_webhook_url_secret_key
NAMES
}

# names_scenario <file> — one values file with every line of <file> as "secretKey: <line>" beside a name.
names_scenario() {
  jq -Rn '[inputs] | to_entries | map({key: "k\(.key)", value: {secretKey: .value, name: "x"}}) | from_entries' < "$1" > "$D/values.yaml"
  scenario
  run_assert
}

# rejected_names <file> — print the lines of <file> that the last run flagged.
rejected_names() {
  local i
  for i in $(grep -o ' k[0-9]*\.secretKey' <<< "$output" | tr -dc '0-9\n'); do sed -n "$((i + 1))p" "$1"; done
}

# fresh_names — 50 vendors x 14 typical suffixes x camelCase, snake_case, kebab-case, UPPER_SNAKE (2800 names).
fresh_names() {
  awk 'BEGIN {
    nv = split("zabbix nagios icinga rundeck teleport kubecost crowdsec wazuh suricata gotify healthchecks paperless immich jellyfin sonarr radarr prowlarr syncthing seafile photoprism freshrss miniflux shlink plausible matomo ghostfolio vikunja wekan hedgedoc bookstack wikijs woodpecker renovate dependencytrack defectdojo anchore kubescape keda karpenter descheduler reloader strimzi debezium redpanda dragonfly scylladb yugabyte vitess proxysql varnish", v, " ")
    ns = split("password|admin password|api token|client secret|jdbc password|db password|encryption key|secret key|license key|root password|ssh known hosts|csrf key|keystore password|signing key", s, "|")
    for (i = 1; i <= nv; i++) for (j = 1; j <= ns; j++) {
      n = split(s[j], w, " "); camel = v[i]; snake = v[i]; kebab = v[i]
      for (k = 1; k <= n; k++) {
        camel = camel toupper(substr(w[k], 1, 1)) substr(w[k], 2); snake = snake "_" w[k]; kebab = kebab "-" w[k]
      }
      print camel; print snake; print kebab; print toupper(snake)
    }
  }'
}

@test "secretKey key-name measurement: the 718 names of the PR review and their snake_case and UPPER_SNAKE forms pass" {
  fx="$BATS_TEST_DIRNAME/fixtures/secret-keynames/review-names.txt"
  { cat "$fx"; tr '-' '_' < "$fx"; tr '-' '_' < "$fx" | tr 'a-z' 'A-Z'; } | sort -u > "$D/names.txt"
  names_scenario "$D/names.txt"
  [ "$status" -eq 0 ] || { rejected_names "$D/names.txt"; false; }
}

@test "secretKey key-name measurement: 882 key names from public chart values and local yaml pass" {
  fx="$BATS_TEST_DIRNAME/fixtures/secret-keynames/chart-keys.txt"
  names_scenario "$fx"
  [ "$status" -eq 0 ] || { rejected_names "$fx"; false; }
}

@test "secretKey key-name measurement: 2800 names of 50 unseen vendors x 14 suffixes pass" {
  fresh_names > "$D/names.txt"
  [ "$(wc -l < "$D/names.txt")" -eq 2800 ]
  names_scenario "$D/names.txt"
  [ "$status" -eq 0 ] || { rejected_names "$D/names.txt"; false; }
}

@test "secretKey key-name measurement: at least 99% of 300 seeded random 20-40 character tokens fail" {
  fx="$BATS_TEST_DIRNAME/fixtures/secret-keynames/random-tokens.txt"
  names_scenario "$fx"
  [ "$status" -ne 0 ]
  [ "$(grep -c '^FINDING' <<< "$output")" -ge 297 ]
}

@test "secretKey key-name rule: a 20+ character name needs words or pronounceable segments for 40% of its letters and digits" {
  printf '%s\n' bana-tuli-movo-kepa-ruto passwordXkQzvWbNrTvL xqzkvwjdbcxqzkvwjdbcxqzkvwjdbc sshKeyPemCrtCerJksTlsCa > "$D/ok.txt"
  names_scenario "$D/ok.txt"
  [ "$status" -eq 0 ] || { rejected_names "$D/ok.txt"; false; }
  printf '%s\n' passwordXkQzvWbNrTvLm passwordxkqzvwbnmtrplgfhds password0123456789012345 \
    ghp_passwordpasswordpasswordpasswordpassword sk_live_adminpasswordsecretkey > "$D/bad.txt"
  names_scenario "$D/bad.txt"
  [ "$status" -ne 0 ]
  [ "$(grep -c '^FINDING' <<< "$output")" -eq 5 ]
}

@test "a {{ template }} value is a reference, not a literal" {
  printf 'auth:\n  password: "{{ .Values.global.pw }}"\n  token: "x {{ .Values.t }}"\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'auth.token'* && $output != *'auth.password'* ]]
}

@test "a base64 PGP private key block fails" {
  key=$(printf -- '-----BEGIN PGP PRIVATE KEY BLOCK-----\nxcA\n' | base64 | tr -d '\n')
  printf 'tls:\n  key: %s\n' "$key" >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  [[ $output == *'[private-key-block] values:values.yaml tls.key'* ]]
}

@test "an allow glob star crosses dots: auth.* allows a nested key" {
  printf 'auth:\n  deep:\n    er:\n      password: x1\n' >> "$D/values.yaml"
  scenario 'allow: ["auth.*"]'
  run_assert
  [ "$status" -eq 0 ]
  scenario 'allow: ["auth.deep.password"]'
  run_assert
  [ "$status" -ne 0 ]
}

@test "a placeholder must be one <...> span: <a>b<c> and <a>b are literals" {
  printf 'auth:\n  password: "<a>b<c>"\n  token: "<a>b"\n  apiKey: "<>"\n  secret: "<a<b>"\n' >> "$D/values.yaml"
  scenario
  run_assert
  [ "$status" -ne 0 ]
  for k in password token apiKey secret; do [[ $output == *"auth.$k"* ]] || { echo "$k"; false; }; done
}
