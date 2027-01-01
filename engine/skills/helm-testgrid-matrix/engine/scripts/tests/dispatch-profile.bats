#!/usr/bin/env bats
# Run the actual dispatcher, profile startup and runner against local stubs.

setup() {
  bats_require_minimum_version 1.5.0
  DISPATCH="$BATS_TEST_DIRNAME/../dispatch-swarm.sh"
  export PROJECT_DIR="$BATS_TEST_TMPDIR/project with spaces" LOG="$BATS_TEST_TMPDIR/calls"
  export REPORTS_DIR="$BATS_TEST_TMPDIR/reports" PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export WAIT_BACKOFF_SLEEP_CMD=true KUBE_CONTEXT=unrelated
  unset CTS_SCENARIOS CTS_INCLUDE_CLOUD_NATIVE RUN_ID SUITE NUM_AGENTS CLUSTER_NAME FAIL_AT INTERRUPT
  SCENARIOS="$PROJECT_DIR/chart-test/scenarios"
  RUN="$REPORTS_DIR/run-Check_1"
  mkdir -p "$PROJECT_DIR/chart" "$PROJECT_DIR/chart-test/asserts" "$SCENARIOS" "$BATS_TEST_TMPDIR/bin"
  echo 'project: {name: local}' > "$PROJECT_DIR/helm-testgrid-matrix.yaml"
  echo 'name: sample' > "$PROJECT_DIR/chart/Chart.yaml"
  cat > "$PROJECT_DIR/chart-test/asserts/check.sh" <<'PROBE'
#!/usr/bin/env bash
set -eu
echo "probe $NAMESPACE $KUBE_CONTEXT" >> "$LOG"
if [[ ${INTERRUPT:-} == 1 ]]; then kill -TERM "$PPID"; exit 1; fi
[[ "$SCENARIO" == "$1" && "$HELM_KUBECONTEXT" == "$KUBE_CONTEXT" ]]
yq -e '
  .product.namespace == strenv(NAMESPACE) and .asserts[0].namespace == strenv(NAMESPACE)
  and .asserts[0].service == ("web." + strenv(NAMESPACE))
  and .asserts[0].controller_namespace == "infra" and .product.release == "sample"
' "$SCENARIO"
PROBE
  chmod +x "$PROJECT_DIR/chart-test/asserts/check.sh"
  cat > "$BATS_TEST_TMPDIR/bin/stub" <<'STUB'
#!/usr/bin/env bash
set -eu
cmd="${0##*/} $*"
echo "$cmd" >> "$LOG"
if [[ $cmd == "kubectl --context "* || $cmd == "helm --kube-context "* ]]; then
  [[ $2 == "kind-$CLUSTER_NAME" && $KUBE_CONTEXT == "$2" && $HELM_KUBECONTEXT == "$2" ]]
fi
if [[ -n ${FAIL_AT:-} && $cmd == *"$FAIL_AT"* ]]; then exit 9; fi
if [[ ${HELM_ALL_DEPLOYED:-} == 1 && $cmd == "helm "*" status "* ]]; then echo '{"info":{"status":"deployed"}}'; exit 0; fi
case "$cmd" in
  "kind create cluster "*) echo "$CLUSTER_NAME" > "$LOG.cluster" ;;
  "kind delete cluster "*) [[ "${!#}" == "$(cat "$LOG.cluster")" ]] && : > "$LOG.cluster" ;;
  "kind get clusters") cat "$LOG.cluster" ;;
  "kubectl config current-context") echo original ;;
  "kubectl config view "*) printf 'apiVersion: v1\nkind: Config\n' ;;
  "kubectl "*"get crd -o name")
    printf 'customresourcedefinition.apiextensions.k8s.io/%s\n' ingressroutes.traefik.io \
      certificates.cert-manager.io gateways.gateway.networking.k8s.io ;;
  "kubectl "*"get crd "*) exit 1 ;;
  "kubectl "*"get ns "*) grep -Fxq "${!#}" "$LOG.ns" ;;
  "kubectl "*"create namespace "*"--dry-run=client"*) echo 'kind: Namespace' ;;
  "kubectl "*"create namespace "*)
    [[ ! -s "$LOG.ns" ]]
    echo "${!#}" > "$LOG.ns" ;;
  "kubectl "*"delete namespace "*)
    [[ -s "$LOG.ns" && "$cmd" == *"delete namespace $(cat "$LOG.ns") "* ]]
    : > "$LOG.ns" ;;
  "kubectl "*"webhookconfigurations"*"-o json")
    printf '%s\n' cert-manager ingress-nginx | jq -Rn '{items:[inputs | {webhooks:[{clientConfig:{service:{namespace:.}}}]}]}' ;;
  "kubectl "*"--dry-run=server"*"-f -") cat >/dev/null ;;
  "kubectl "*"apply -f -") cat >/dev/null ;;
  "kubectl "*"apply --server-side "*)
    while [[ "$1" != -f ]]; do shift; done
    [[ "$(yq -N '.metadata.namespace' "$2" | sort -u)" == "$(cat "$LOG.ns")" ]]
    echo "fixture $(cat "$LOG.ns")" >> "$LOG" ;;
  "helm "*"status traefik "*) echo '{"info":{"status":"deployed"}}' ;;
  "helm "*"upgrade --install sample "*)
    [[ -s "$LOG.ns" && "$cmd" == *"--namespace $(cat "$LOG.ns") "* ]] ;;
  "helm show values "*) echo '{}' ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/stub"
  for tool in kind docker helm kubectl minikube; do ln -s stub "$BATS_TEST_TMPDIR/bin/$tool"; done
  : > "$LOG"
  scenario first
}

scenario() {
  cat > "$SCENARIOS/$1.yaml" <<YAML
id: $1
cluster: {provider: ${2:-kind}, k8s_version: v1.36.1}
product: {chart: ./chart, namespace: sample, release: sample, namespace_labels: {team: test}}
asserts: [{type: check, namespace: sample, service: web.sample, controller_namespace: infra}]
YAML
}

dispatch() {
  run bash "$DISPATCH" "$PROJECT_DIR" all 1 run-Check_1 "$@"
  echo "$output" >&2
}

@test "profile dispatch: validate flags before writes and preserve porcelain dry runs" {
  dispatch --profile core --addons cilium --run
  [ "$status" -eq 2 ]
  [[ "$output" == *conflict* ]]
  dispatch --profile --run
  [ "$status" -eq 2 ]
  dispatch --addons
  [ "$status" -eq 2 ]
  dispatch --dry-run --profile vanilla --porcelain
  [ "$status" -eq 0 ]
  [ "$output" = "first"$'\t'"$SCENARIOS/first.yaml" ]
  [ ! -e "$REPORTS_DIR" ]
  [ ! -s "$LOG" ]
}

@test "profile dispatch: write the resolved addon list even for briefs without starting kind" {
  dispatch --profile core --addons -ingress-nginx,+traefik,traefik
  [ "$status" -eq 0 ]
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.cluster_profile=="core" and .enabled_addons==["cert-manager","traefik"]'
  [ ! -s "$LOG" ]
}

@test "profile dispatch: run-meta k8s_version is the profile cluster version, not the scenario's" {
  dispatch --profile core
  [ "$status" -eq 0 ]
  [ "$(yq '.k8s_version' "$RUN/run-meta.yaml")" = "$(yq '.kubernetes.kind' "$BATS_TEST_DIRNAME/../../defaults/versions.yaml")" ]
  printf 'kubernetes:\n  kind: v1.29.4\n' > "$PROJECT_DIR/chart-test/versions.yaml"
  rm -rf "$REPORTS_DIR"
  dispatch --profile core
  [ "$status" -eq 0 ]
  [ "$(yq '.k8s_version' "$RUN/run-meta.yaml")" = v1.29.4 ]
}

@test "profile dispatch: an invalid profile kubernetes.kind version exits 2 before writing anything" {
  printf 'kubernetes:\n  kind: latest\n' > "$PROJECT_DIR/chart-test/versions.yaml"
  dispatch --profile core
  [ "$status" -eq 2 ]
  [[ "$output" == *INFRA_ERROR* ]]
  [ ! -e "$RUN" ]
  [ ! -e "$REPORTS_DIR" ]
}

@test "profile dispatch: a kubernetes.kind version without a patch is rejected" {
  printf 'kubernetes:\n  kind: v1.31\n' > "$PROJECT_DIR/chart-test/versions.yaml"
  dispatch --profile core
  [ "$status" -eq 2 ]
  [ ! -e "$RUN" ]
}

@test "profile dispatch: a null kubernetes.kind is rejected and a missing key keeps the engine default" {
  printf 'kubernetes:\n  kind: ~\n' > "$PROJECT_DIR/chart-test/versions.yaml"
  dispatch --profile core
  [ "$status" -eq 2 ]
  [ ! -e "$RUN" ]
  printf 'kubernetes:\n  other: v9.9.9\n' > "$PROJECT_DIR/chart-test/versions.yaml"
  dispatch --profile core
  [ "$status" -eq 0 ]
  [ "$(yq '.k8s_version' "$RUN/run-meta.yaml")" = "$(yq '.kubernetes.kind' "$BATS_TEST_DIRNAME/../../defaults/versions.yaml")" ]
}

@test "non-profile dispatch: run-meta k8s_version stays the scenario's" {
  dispatch
  [ "$status" -eq 0 ]
  [ "$(yq '.k8s_version' "$RUN/run-meta.yaml")" = v1.36.1 ]
  ! yq -e 'has("cluster_profile")' "$RUN/run-meta.yaml"
}

@test "profile dispatch: one admitted cluster, distinct namespaces, scoped assertions and synchronous cleanup" {
  scenario second
  scenario third gke
  for file in "$SCENARIOS"/*.yaml; do yq -i 'del(.cluster.k8s_version)' "$file"; done
  dispatch --include-cloud-native --addons +traefik --run
  [ "$status" -eq 0 ]
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.cluster_profile=="vanilla" and .enabled_addons==["traefik"]'
  yq -e '.pass == 2 and .fail == 0 and .skip == 1 and .scenarios[2].status == "AUTHORED"' "$RUN/result.yaml"
  [ "$(grep -c '^kind create cluster ' "$LOG")" -eq 1 ]
  [ "$(grep -c '^kind delete cluster ' "$LOG")" -eq 1 ]
  [ "$(grep -c '^helm upgrade --install traefik ' "$LOG")" -eq 1 ]
  [ "$(grep -c '^probe ' "$LOG")" -eq 2 ]
  [ "$(awk '/^probe / {print $2}' "$LOG" | sort -u | wc -l)" -eq 2 ]
  local name ctx
  name=$(awk '/^kind create cluster/ {print $5}' "$LOG")
  [[ $name == helm-testgrid-matrix-* && ${#name} -le 49 ]]
  ctx="kind-$name"
  awk '/--dry-run=server/ {ready=NR} / create namespace / && (!ready || ready>=NR) {exit 1}' "$LOG"
  for id in first second; do
    ns=$(yq '.product.namespace' "$RUN"/scenario-"$id"-*/artifacts/scenario.yaml)
    [[ "$ns" =~ ^[a-z0-9][-a-z0-9]*[a-z0-9]$ && ${#ns} -le 63 && "$ns" != sample ]]
    grep -Fx "kubectl --context $ctx create namespace $ns" "$LOG"
    grep -Fx "kubectl --context $ctx label namespace $ns team=test" "$LOG"
    grep -Fx "probe $ns $ctx" "$LOG"
    grep -F "kubectl --context $ctx delete namespace $ns " "$LOG" | grep -F -- '--wait=true' | grep -F -- '--timeout='
    [ "$(yq '.scenario_path' "$RUN"/scenario-"$id"-*/result.yaml)" = "chart-test/scenarios/$id.yaml" ]
    [ "$(yq '.product.namespace' "$SCENARIOS/$id.yaml")" = sample ]
  done
  [ ! -s "$LOG.ns" ]
  [ ! -s "$LOG.cluster" ]
}

@test "profile dispatch: reuse the installed addon and scope a local raw manifest without editing inputs" {
  cat > "$PROJECT_DIR/fixture.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: data, namespace: sample}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: implicit}
YAML
  yq -i '.cluster.preinstall = [
    {"chart":"traefik/traefik","release":"traefik","namespace":"traefik","version":"1.0.0"},
    {"kind":"raw_manifest","path":"fixture.yaml","namespace":"sample"}
  ]' "$SCENARIOS/first.yaml"
  dispatch --profile vanilla --addons traefik --run
  [ "$status" -eq 0 ]
  yq -e '.pass == 1' "$RUN/result.yaml"
  [ "$(grep -c 'upgrade --install traefik ' "$LOG")" -eq 1 ]
  jq -e '.preinstalls == {}' "$RUN"/scenario-first-*/artifacts/versions.json
  [ "$(yq '.cluster.preinstall[0].version' "$RUN"/scenario-first-*/artifacts/scenario.yaml)" = 1.0.0 ]
  ns=$(awk '/^probe / {print $2}' "$LOG")
  grep -Fx "fixture $ns" "$LOG"
  [ "$(yq -N '.metadata.namespace' "$PROJECT_DIR/fixture.yaml")" = $'sample\nnull' ]
  [ "$(yq -N '.metadata.namespace' "$RUN"/scenario-first-*/artifacts/fixtures/fixture.yaml)" = "$ns"$'\n'"$ns" ]
}

@test "profile dispatch: cluster-local hosts and fixture SANs follow the profile namespace" {
  cat > "$PROJECT_DIR/chart-test/asserts/hosts.sh" <<'PROBE'
#!/usr/bin/env bash
set -eu
yq -e '
  .asserts[1].tls_host == "sample." + strenv(NAMESPACE) + ".svc" and
  .asserts[1].gateway_host == "grpc-backend." + strenv(NAMESPACE) + ".svc.cluster.local" and
  .asserts[2].tls_host == "sample.test.local" and .asserts[2].gateway_host == "sample.other.svc" and
  .asserts[3].gateway_host == "sample.sample.example.com"
' "$1"
PROBE
  chmod +x "$PROJECT_DIR/chart-test/asserts/hosts.sh"
  cat > "$PROJECT_DIR/leaf.yaml" <<'YAML'
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: sample-tls, namespace: sample}
spec:
  commonName: "sample.sample.svc"
  dnsNames: ["sample.sample.svc", "sample.sample.svc.cluster.local", "sample.test.local", "sample.sample.svc-x", "sample.other.svc"]
YAML
  yq -i '
    .cluster.preinstall = [{"kind":"raw_manifest","path":"leaf.yaml","namespace":"sample"}] |
    .asserts += [
      {"type":"hosts","namespace":"sample","tls_host":"sample.sample.svc","gateway_host":"grpc-backend.sample.svc.cluster.local"},
      {"type":"hosts","namespace":"sample","tls_host":"sample.test.local","gateway_host":"sample.other.svc"},
      {"type":"hosts","namespace":"sample","gateway_host":"sample.sample.example.com"}
    ]' "$SCENARIOS/first.yaml"
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.pass == 1 and .fail == 0' "$RUN/result.yaml"
  ns=$(awk '/^probe / {print $2}' "$LOG")
  [ "$(yq -o=json -I0 '.spec.dnsNames' "$RUN"/scenario-first-*/artifacts/fixtures/leaf.yaml)" = \
    "[\"sample.$ns.svc\",\"sample.$ns.svc.cluster.local\",\"sample.test.local\",\"sample.sample.svc-x\",\"sample.other.svc\"]" ]
  [ "$(yq '.spec.commonName' "$RUN"/scenario-first-*/artifacts/fixtures/leaf.yaml)" = "sample.$ns.svc" ]
  [ "$(yq '.spec.commonName' "$PROJECT_DIR/leaf.yaml")" = sample.sample.svc ]
}

@test "profile dispatch: every example scenario with a namespace host agrees with its SAN under a profile" {
  local src="$BATS_TEST_DIRNAME/../../../examples/sample-product-chart" id file ns
  local ids=(certificates-cert-manager-self-signed-ca tls-cert-manager-self-signed
    gateway-api-istio-gateway-api-basic gateway-api-envoy-gateway-tlsroute
    gateway-api-envoy-gateway-grpcroute gateway-api-envoy-gateway-httproute)
  rm -rf "$PROJECT_DIR"
  mkdir -p "$PROJECT_DIR"
  cp -R "$src/chart" "$src/chart-test" "$PROJECT_DIR/"
  echo 'project: {name: local}' > "$PROJECT_DIR/helm-testgrid-matrix.yaml"
  for id in "${ids[@]}"; do
    file=$(grep -rlx "id: $id" "$PROJECT_DIR/chart-test/scenarios")
    mv "$file" "$BATS_TEST_TMPDIR/keep-$id.yaml"
  done
  rm -rf "$PROJECT_DIR/chart-test/scenarios"
  mkdir -p "$PROJECT_DIR/chart-test/scenarios"
  for id in "${ids[@]}"; do mv "$BATS_TEST_TMPDIR/keep-$id.yaml" "$PROJECT_DIR/chart-test/scenarios/$id.yaml"; done
  # A declared gap is a SKIP with no remap; this test checks the remap itself.
  for file in "$PROJECT_DIR"/chart-test/scenarios/*.yaml; do yq -i 'del(.labels.unsupported_under_profile)' "$file"; done
  HELM_ALL_DEPLOYED=1 dispatch --profile vanilla --no-derive-addons --run
  for id in "${ids[@]}"; do
    file=$(ls "$RUN"/scenario-"$id"-*/profile-scenario.yaml)
    ns=$(yq '.product.namespace' "$file")
    [[ $ns == htm-* ]]
    # Every host the asserts name that began with the source namespace now names the profile namespace.
    for host in $(yq -r '.asserts[] | (.tls_host, .gateway_host) | select(. != null)' "$file"); do
      [[ $host != *.sample.svc* ]]
      [[ $host != *.svc* || $host == *".$ns.svc"* ]]
    done
  done
  # The certificate the product serves is issued for the host its assert verifies.
  local leaf host
  leaf=$(ls "$RUN"/scenario-tls-cert-manager-self-signed-*/artifacts/fixtures/*leaf-certificate.yaml)
  ns=$(yq '.product.namespace' "$RUN"/scenario-tls-cert-manager-self-signed-*/profile-scenario.yaml)
  host=$(yq '.asserts[] | select(.type == "tls-cert-valid") | .tls_host' "$RUN"/scenario-tls-cert-manager-self-signed-*/profile-scenario.yaml)
  [ "$host" = "sample.$ns.svc" ]
  yq -e '.spec.dnsNames | contains(["'"$host"'"])' "$leaf"
  [ "$(yq '.spec.commonName' "$leaf")" = "$host" ]
}

@test "profile dispatch: failed product install cleans its namespace and preserves the next scenario" {
  scenario second
  yq -i '.product.release = "broken"' "$SCENARIOS/first.yaml"
  FAIL_AT='upgrade --install broken ' dispatch --run --profile vanilla
  yq -e '.pass == 1 and .fail == 1 and .scenarios[0].status == "FAIL"' "$RUN/result.yaml"
  [ "$(grep -c ' delete namespace ' "$LOG")" -eq 2 ]
  [ "$(grep -c '^kind create cluster ' "$LOG")" -eq 1 ]
  [ "$(grep -c '^kind delete cluster ' "$LOG")" -eq 1 ]
  [ ! -s "$LOG.ns" ]
  [ ! -s "$LOG.cluster" ]
}

@test "profile dispatch: SIGTERM at an assertion records interruption and cleans up before stopping" {
  scenario second
  INTERRUPT=1 dispatch --profile vanilla --run
  [ "$status" -ne 0 ]
  yq -e '.fail == 1 and .scenarios[0].status == "INTERRUPTED"' "$RUN/result.yaml"
  yq -e '.status == "INTERRUPTED"' "$RUN"/scenario-first-*/result.yaml
  [ "$(grep -c ' delete namespace ' "$LOG")" -eq 1 ]
  [ "$(grep -c '^kind delete cluster ' "$LOG")" -eq 1 ]
  [ ! -s "$LOG.ns" ]
  [ ! -s "$LOG.cluster" ]
}

@test "profile dispatch: missing shared Helm dependencies fail before install and never mutate the profile" {
  yq -i '.cluster.preinstall = [{"chart":"sample/foo","release":"foo","namespace":"shared"}]' "$SCENARIOS/first.yaml"
  dispatch --profile vanilla --run
  yq -e '.fail == 1' "$RUN/result.yaml"
  yq -e '.fail_stage == "preinstall"' "$RUN"/scenario-first-*/result.yaml
  grep -F 'status foo --namespace shared' "$LOG"
  grep -F 'delete namespace htm-' "$LOG"
  run -1 grep -E 'upgrade --install|delete namespace shared' "$LOG"
}

@test "profile dispatch: namespace cleanup failure invalidates PASS and stops reuse" {
  scenario second
  FAIL_AT='delete namespace' dispatch --profile vanilla --run
  [ "$status" -eq 2 ]
  [[ "$output" == *INFRA_ERROR* ]]
  [[ "$output" != *"==> PASS"* ]]
  yq -e '.fail == 1 and .pass == 0 and .scenarios[0].status == "FAIL"' "$RUN/result.yaml"
  yq -e '.status == "FAIL" and .fail_stage == "namespace-cleanup"' "$RUN"/scenario-first-*/result.yaml
  [ "$(grep -c '^probe ' "$LOG")" -eq 1 ]
  [ ! -s "$LOG.cluster" ]
}

@test "profile dispatch: never delete a namespace that failed creation" {
  FAIL_AT='create namespace' dispatch --profile vanilla --run
  [ "$status" -eq 2 ]
  [[ "$output" == *INFRA_ERROR* ]]
  run -1 grep -E 'delete namespace|upgrade --install sample' "$LOG"
  [ ! -s "$LOG.cluster" ]
}

@test "profile dispatch: readiness failure aborts before product install and releases the profile once" {
  FAIL_AT='Ready nodes' dispatch --run --profile vanilla
  [ "$status" -eq 2 ]
  [[ "$output" == *INFRA_ERROR* ]]
  [ "$(grep -c '^kind delete cluster ' "$LOG")" -eq 1 ]
  run -1 grep -E 'create namespace|upgrade --install sample' "$LOG"
}

@test "profile dispatch: failed fresh creation never deletes the preexisting cluster" {
  FAIL_AT='kind create cluster' dispatch --run --profile vanilla
  [ "$status" -eq 2 ]
  [[ "$output" == *INFRA_ERROR* ]]
  run -1 grep -E 'kind delete|create namespace' "$LOG"
}

@test "profile dispatch: an authored-only run never boots or deletes a cluster" {
  scenario first eks
  dispatch --include-cloud-native --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.skip == 1 and .scenarios[0].status == "AUTHORED"' "$RUN/result.yaml"
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.enabled_addons == []'
  [ ! -s "$LOG" ]
}

@test "profile dispatch: incompatible CNI requests fail before kind startup" {
  yq -i '.cluster.cni.provider = "cilium"' "$SCENARIOS/first.yaml"
  dispatch --profile vanilla --run
  [ "$status" -eq 2 ]
  [[ "$output" == *CNI* ]]
  [ ! -s "$LOG" ]
}

@test "profile dispatch: reject incompatible local providers before starting a partial batch" {
  scenario second k3d
  dispatch --profile vanilla --run
  [ "$status" -eq 2 ]
  [[ "$output" == *kind* ]]
  [ ! -s "$LOG" ]
}

@test "profile dispatch: a scenario that declares unsupported_under_profile is a SKIP with its reason and starts no cluster" {
  yq -i '.labels.unsupported_under_profile = "static certificate: fixed SAN"' "$SCENARIOS/first.yaml"
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.pass == 0 and .fail == 0 and .skip == 1 and .scenarios[0].status == "SKIP"' "$RUN/result.yaml"
  yq -e '.status == "SKIP" and (.asserts | length) == 0 and .fail_msg == "unsupported under a profile: static certificate: fixed SAN"' \
    "$RUN"/scenario-first-*/result.yaml
  [ ! -s "$LOG" ]
}

@test "profile dispatch: a declared SKIP does not stop the next scenario from running" {
  scenario second
  yq -i '.labels.unsupported_under_profile = "static certificate: fixed SAN"' "$SCENARIOS/first.yaml"
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.pass == 1 and .skip == 1 and .scenarios[0].status == "SKIP" and .scenarios[1].status == "PASS"' "$RUN/result.yaml"
  [ "$(grep -c '^probe ' "$LOG")" -eq 1 ]
  [ "$(grep -c '^kind create cluster ' "$LOG")" -eq 1 ]
}

@test "plain dispatch: the unsupported_under_profile label does not skip the scenario" {
  yq -i '.labels.unsupported_under_profile = "static certificate: fixed SAN"' "$SCENARIOS/first.yaml"
  dispatch --run
  yq -e '.skip == 0 and .scenarios[0].status != "SKIP"' "$RUN/result.yaml"
  [ "$(grep -c '^kind create cluster ' "$LOG")" -eq 1 ]
}

@test "profile dispatch: the static-certificate example scenarios are SKIP under a profile" {
  local src="$BATS_TEST_DIRNAME/../../../examples/sample-product-chart/chart-test/scenarios/certificates"
  rm "$SCENARIOS/first.yaml"
  cp "$src/tls-manual-secret.yaml" "$src/tls-mounted-projected.yaml" "$SCENARIOS/"
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.pass == 0 and .fail == 0 and .skip == 2 and .scenarios[0].status == "SKIP" and .scenarios[1].status == "SKIP"' "$RUN/result.yaml"
  grep -q 'sample.sample.svc' "$RUN"/scenario-tls-manual-secret-*/result.yaml
  grep -q 'sample.sample.svc' "$RUN"/scenario-tls-mounted-projected-*/result.yaml
  [ ! -s "$LOG" ]
}

@test "profile dispatch: the namespace-literal gateway example scenarios are SKIP under a profile" {
  local src="$BATS_TEST_DIRNAME/../../../examples/sample-product-chart/chart-test/scenarios/gateway-api"
  rm "$SCENARIOS/first.yaml"
  cp "$src"/gateway-api-envoy-gateway-cert-manager-tls.yaml \
    "$src"/gateway-api-istio-gateway-api-multi-listener.yaml \
    "$src"/gateway-api-backend-tls-policy.yaml \
    "$src"/gateway-api-istio-gateway-api-backend-tls-policy.yaml "$SCENARIOS/"
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.pass == 0 and .fail == 0 and .skip == 4' "$RUN/result.yaml"
  yq -e '[.scenarios[].status] | all_c(. == "SKIP")' "$RUN/result.yaml"
  for id in gateway-api-envoy-gateway-cert-manager-tls gateway-api-istio-gateway-api-multi-listener \
    gateway-api-backend-tls-policy gateway-api-istio-gateway-api-backend-tls-policy; do
    grep -q 'cannot follow the profile namespace\|sample/sample' "$RUN"/scenario-"$id"-*/result.yaml
  done
  [ ! -s "$LOG" ]
}

@test "profile dispatch: the scenarios whose preinstall the profile gate rejects are SKIP under a profile" {
  local root="$BATS_TEST_DIRNAME/../../../examples/sample-product-chart/chart-test/scenarios"
  local -a ids=(
    gateway-api-istio-gateway-api-basic gateway-api-istio-ingress
    gateway-api-envoy-gateway-httproute gateway-api-envoy-gateway-grpcroute
    gateway-api-envoy-gateway-security-policy-attach
    gateway-api-contour-gateway-api-basic gateway-api-contour-gateway-api-response-header-modifier
    gateway-api-contour-gateway-api-route-precedence gateway-api-reference-grant)
  rm "$SCENARIOS/first.yaml"
  for id in "${ids[@]}"; do cp "$root/gateway-api/$id.yaml" "$SCENARIOS/"; done
  cp "$root/service-mesh/service-mesh-linkerd-live.yaml" "$SCENARIOS/"
  ids+=(service-mesh-linkerd-live)
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.pass == 0 and .fail == 0 and .skip == 10' "$RUN/result.yaml"
  yq -e '[.scenarios[].status] | all_c(. == "SKIP")' "$RUN/result.yaml"
  for id in "${ids[@]}"; do
    grep -q 'the profile gate rejects' "$RUN"/scenario-"$id"-*/result.yaml
  done
  [ ! -s "$LOG" ]
}

@test "profile dispatch: no example scenario that the profile preinstall gate rejects lacks unsupported_under_profile" {
  local root="$BATS_TEST_DIRNAME/../../../examples/sample-product-chart/chart-test/scenarios"
  # The gate (lib/profile-scenario.sh) rejects a raw_manifest preinstall whose namespace is not
  # the product namespace. The runner remaps the product namespace first, so compare against it.
  local -a files
  mapfile -t files < <(find "$root" -name '*.yaml')
  run yq -r '
    .product.namespace as $p
    | select([(.cluster.preinstall // [])[] | select((.kind // "helm") == "raw_manifest" and (.namespace // "") != $p)] | length > 0)
    | select((.labels.unsupported_under_profile // "") == "")
    | .id' "${files[@]}"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "unlabelled, rejected by the profile gate:"; echo "$output"; false; }
}

# The profile gate (lib/profile-scenario.sh) runs `helm status <release> -n <namespace>` for every helm
# preinstall outside the product namespace. Only a profile addon deploys a release, so any other
# release fails the run with "Profile requires a deployed release". The addon release names are the
# queue_chart calls in lib/profile-addons.sh.

# Prints "<namespace>/<release>" for each chart that a profile addon deploys. It runs the real
# queue_addon of ADDONS_LIB for every addon in ADDONS_MATRIX (istio in ambient mode, which queues
# the most charts), so a computed namespace is resolved and an addon without an installer fails.
ADDONS_LIB=$BATS_TEST_DIRNAME/../lib/profile-addons.sh
ADDONS_MATRIX=$BATS_TEST_DIRNAME/../../profiles/addons.yaml
profile_addon_pairs() {
  local -a addons
  mapfile -t addons < <(yq -r '.addons[]' "$ADDONS_MATRIX") || return 1
  [ "${#addons[@]}" -gt 0 ] || { echo "no addons in $ADDONS_MATRIX" >&2; return 1; }
  # The pins only need to exist: queue_chart is replaced, so no catalog lookup runs.
  bash -c '
    versions="{\"preinstalls\":{\"linkerd\":{},\"linkerd-crds\":{},\"ingress-nginx\":{}}}"
    releases=() namespaces=() required_crds=() webhooks=()
    . "$1"; shift
    queue_chart() { printf "%s/%s\n" "$2" "$1"; }
    for addon; do queue_addon "$addon" ambient || exit 1; done
    # queue_addon only checks the cilium CRD; install-cilium.sh owns the release pair.
    cilium_release_pair
  ' _ "$ADDONS_LIB" "${addons[@]}" || return 1
}

# Prints "<id>" for each scenario that the gate rejects and that has no unsupported_under_profile label.
# Only a kind scenario reaches the gate: an eks, aks or gke scenario is authored-only (the runner
# exits before any preinstall), so it needs no label.
unlabelled_helm_rejected() {
  local pairs addons
  pairs=$(profile_addon_pairs) || return 1
  addons=$(jq -R . <<<"$pairs" | jq -sc .)
  yq -o=json -I0 '.' "$@" | jq -r --argjson addons "$addons" '
    .product.namespace as $p
    | select((.cluster.provider // "kind") == "kind")
    | select([(.cluster.preinstall // [])[]
        | select((.kind // "helm") == "helm" and (.namespace // "") != $p)
        | select(((.namespace // "") + "/" + .release) | IN($addons[]) | not)] | length > 0)
    | select((.labels.unsupported_under_profile // "") == "")
    | .id'
}

# Prints "<id>: <problem>" for each scenario whose label claims the helm-status cause ("the profile
# gate rejects the helm preinstall: it needs ...") and is wrong. The pairs the label names (the text
# before the first comma) must be exactly the <namespace>/<release> pairs of the scenario's helm
# preinstalls outside the product namespace that no profile addon deploys. A label on a scenario
# that the gate does not reject (addon-only, or an authored-only cloud scenario) names none. A label
# of another cause (raw_manifest, a fixed namespace) is not checked here.
mislabelled_helm_rejected() {
  local pairs addons
  pairs=$(profile_addon_pairs) || return 1
  addons=$(jq -R . <<<"$pairs" | jq -sc .)
  yq -o=json -I0 '.' "$@" | jq -r --argjson addons "$addons" '
    .product.namespace as $p
    | (.labels.unsupported_under_profile // "") as $label
    | ($label | capture("^the profile gate rejects the helm preinstall: it needs (?<need>[^,]*)").need
        | [match("[A-Za-z0-9._-]+/[A-Za-z0-9._-]+"; "g").string] | unique) as $named
    | (if (.cluster.provider // "kind") == "kind" then
        [(.cluster.preinstall // [])[]
          | select((.kind // "helm") == "helm" and (.namespace // "") != $p)
          | ((.namespace // "") + "/" + .release)
          | select(IN($addons[]) | not)] | unique
      else [] end) as $rejected
    | select($named != $rejected)
    | "\(.id): label names \($named | join(",")), the gate rejects \($rejected | join(","))"'
}

@test "profile gate lint: a helm preinstall that no profile addon deploys needs unsupported_under_profile" {
  cat > "$BATS_TEST_TMPDIR/stub.yaml" <<'YAML'
id: stub
product: {namespace: sample, release: sample}
cluster:
  preinstall:
    - {kind: helm, chart: hashicorp/vault, release: vault, namespace: vault}
YAML
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ "$output" = stub ]
  yq -i '.labels.unsupported_under_profile = "needs vault/vault"' "$BATS_TEST_TMPDIR/stub.yaml"
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ -z "$output" ]
  # A profile addon release, a release in the product namespace and a raw_manifest are not this class.
  yq -i 'del(.labels) | .cluster.preinstall = [
    {"kind": "helm", "release": "cert-manager", "namespace": "cert-manager"},
    {"kind": "helm", "release": "sidecar", "namespace": "sample"},
    {"kind": "raw_manifest", "path": "x.yaml", "namespace": "other"}]' "$BATS_TEST_TMPDIR/stub.yaml"
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ -z "$output" ]
  # An authored-only cloud scenario never reaches the gate, so its foreign release is not this class.
  yq -i '.cluster.provider = "eks" | .cluster.preinstall = [{"kind": "helm", "release": "vault", "namespace": "vault"}]' "$BATS_TEST_TMPDIR/stub.yaml"
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  yq -i '.cluster.provider = "kind"' "$BATS_TEST_TMPDIR/stub.yaml"
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ "$output" = stub ]
}

@test "profile gate lint: a label must name the helm releases that the gate rejects" {
  cat > "$BATS_TEST_TMPDIR/stub.yaml" <<'YAML'
id: stub
product: {namespace: sample, release: sample}
labels:
  unsupported_under_profile: "the profile gate rejects the helm preinstall: it needs a deployed release vault/vault, and no profile addon installs it"
cluster:
  preinstall:
    - {kind: helm, chart: hashicorp/vault, release: vault, namespace: vault}
YAML
  run mislabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # A wrong namespace or a wrong release in the text.
  for text in vault-ns/vault vault/vault2; do
    yq -i ".labels.unsupported_under_profile = \"the profile gate rejects the helm preinstall: it needs a deployed release $text, and no profile addon installs it\"" "$BATS_TEST_TMPDIR/stub.yaml"
    run mislabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
    [[ $output == "stub: label names $text,"* ]]
  done
  # A label that names only one of two rejected releases.
  yq -i '.labels.unsupported_under_profile = "the profile gate rejects the helm preinstall: it needs a deployed release vault/vault, and no profile addon installs it"
    | .cluster.preinstall += [{"kind": "helm", "release": "keda", "namespace": "keda"}]' "$BATS_TEST_TMPDIR/stub.yaml"
  run mislabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [[ $output == "stub: label names vault/vault, the gate rejects keda/keda,vault/vault" ]]
  # A stale label: the release left the preinstall.
  yq -i '.cluster.preinstall = [{"kind": "helm", "release": "sidecar", "namespace": "sample"}]' "$BATS_TEST_TMPDIR/stub.yaml"
  run mislabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [[ $output == "stub: label names vault/vault, the gate rejects " ]]
  # A false label: every release outside the product namespace is a profile addon release.
  yq -i '.labels.unsupported_under_profile = "the profile gate rejects the helm preinstall: it needs a deployed release metallb-system/metallb, and no profile addon installs it"
    | .cluster.preinstall = [{"kind": "helm", "release": "metallb", "namespace": "metallb-system"}]' "$BATS_TEST_TMPDIR/stub.yaml"
  run mislabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [[ $output == "stub: label names metallb-system/metallb, the gate rejects " ]]
  # A false label on an authored-only cloud scenario: it never reaches the gate.
  yq -i '.labels.unsupported_under_profile = "the profile gate rejects the helm preinstall: it needs a deployed release vault/vault, and no profile addon installs it"
    | .cluster.provider = "eks" | .cluster.preinstall = [{"kind": "helm", "release": "vault", "namespace": "vault"}]' "$BATS_TEST_TMPDIR/stub.yaml"
  run mislabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [[ $output == "stub: label names vault/vault, the gate rejects " ]]
  # A label of another cause is not this check, even when its text holds "it needs".
  for text in "the profile gate rejects raw_manifest x.yaml (no namespace); product namespace required" \
    "the fixture names the namespace sample, so it needs a/b"; do
    yq -i ".cluster.provider = \"kind\" | .labels.unsupported_under_profile = \"$text\"" "$BATS_TEST_TMPDIR/stub.yaml"
    run mislabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

@test "profile dispatch: every helm-status label names the releases that the gate rejects" {
  local root="$BATS_TEST_DIRNAME/../../../examples/sample-product-chart/chart-test/scenarios"
  local -a files
  mapfile -t files < <(find "$root" -name '*.yaml')
  run mislabelled_helm_rejected "${files[@]}"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "label does not match the gate:"; echo "$output"; false; }
}

@test "profile gate lint: the cilium pair comes from install-cilium.sh" {
  local lib_dir=$BATS_TEST_DIRNAME/../lib
  cp "$ADDONS_LIB" "$BATS_TEST_TMPDIR/profile-addons.sh"
  sed -e 's|^CILIUM_NAMESPACE=kube-system$|CILIUM_NAMESPACE=cilium-system|' -e 's|^CILIUM_RELEASE=cilium$|CILIUM_RELEASE=cni|' \
    "$lib_dir/install-cilium.sh" > "$BATS_TEST_TMPDIR/install-cilium.sh"
  if cmp -s "$lib_dir/install-cilium.sh" "$BATS_TEST_TMPDIR/install-cilium.sh"; then false; fi
  ADDONS_LIB=$BATS_TEST_TMPDIR/profile-addons.sh
  run profile_addon_pairs
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qx 'cilium-system/cni'
  if printf '%s\n' "$output" | grep -qx 'kube-system/cilium'; then false; fi
  # The release of a scenario at the old pair is now rejected.
  cat > "$BATS_TEST_TMPDIR/stub.yaml" <<'YAML'
id: stub
product: {namespace: sample, release: sample}
cluster:
  preinstall:
    - {kind: helm, chart: cilium/cilium, release: cilium, namespace: kube-system}
YAML
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ "$output" = stub ]
  # The install uses the same pair: the helm call carries the release and the namespace.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "helm $*"\n' > "$BATS_TEST_TMPDIR/bin/helm"
  chmod +x "$BATS_TEST_TMPDIR/bin/helm"
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" K8S_SERVICE_HOST=10.0.0.1 CLUSTER_NAME=x CTS_CNI_VERSION=1.19.4 \
    bash "$BATS_TEST_TMPDIR/install-cilium.sh"
  [ "$status" -eq 0 ]
  [[ $output == *"helm upgrade --install cni cilium "*"--namespace cilium-system "* ]]
}

@test "profile gate lint: the addon pairs come from profile-addons.sh" {
  local real_lib=$ADDONS_LIB
  run profile_addon_pairs
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qx 'envoy-gateway-system/envoy-gateway'
  printf '%s\n' "$output" | grep -qx 'metallb-system/metallb'
  printf '%s\n' "$output" | grep -qx 'gatekeeper-system/gatekeeper'
  printf '%s\n' "$output" | grep -qx 'istio-system/istiod'
  printf '%s\n' "$output" | grep -qx 'kube-system/cilium'
  # A queue_chart added to profile-addons.sh reaches the lint without a change to this file.
  cp "$(dirname "$ADDONS_LIB")/install-cilium.sh" "$BATS_TEST_TMPDIR/"
  sed 's|^\( *contour) required_crds+=(httpproxies.projectcontour.io)\) ;;|\1; queue_chart extra-rel extra-ns ;;|' \
    "$ADDONS_LIB" > "$BATS_TEST_TMPDIR/extra-addons.sh"
  if cmp -s "$ADDONS_LIB" "$BATS_TEST_TMPDIR/extra-addons.sh"; then false; fi
  cat > "$BATS_TEST_TMPDIR/stub.yaml" <<'YAML'
id: stub
product: {namespace: sample, release: sample}
cluster:
  preinstall:
    - {kind: helm, chart: x/extra, release: extra-rel, namespace: extra-ns}
YAML
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ "$output" = stub ]
  ADDONS_LIB=$BATS_TEST_TMPDIR/extra-addons.sh
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # A namespace change in profile-addons.sh makes the old pair a rejected release.
  sed 's|ns=metallb-system|ns=metallb|' "$real_lib" > "$BATS_TEST_TMPDIR/ns-addons.sh"
  if cmp -s "$real_lib" "$BATS_TEST_TMPDIR/ns-addons.sh"; then false; fi
  ADDONS_LIB=$BATS_TEST_TMPDIR/ns-addons.sh
  yq -i '.cluster.preinstall = [{"kind": "helm", "release": "metallb", "namespace": "metallb-system"}]' "$BATS_TEST_TMPDIR/stub.yaml"
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/stub.yaml"
  [ "$output" = stub ]
}

@test "profile gate lint: an addon without an installer fails the lint loudly" {
  printf 'addons: [nonesuch]\n' > "$BATS_TEST_TMPDIR/addons.yaml"
  ADDONS_MATRIX=$BATS_TEST_TMPDIR/addons.yaml
  run profile_addon_pairs
  [ "$status" -ne 0 ]
  [[ $output == *"No installer for nonesuch"* ]]
  run unlabelled_helm_rejected "$BATS_TEST_TMPDIR/addons.yaml"
  [ "$status" -ne 0 ]
}

@test "profile dispatch: no example scenario that needs a release no profile addon deploys lacks unsupported_under_profile" {
  local root="$BATS_TEST_DIRNAME/../../../examples/sample-product-chart/chart-test/scenarios"
  local -a files
  mapfile -t files < <(find "$root" -name '*.yaml')
  run unlabelled_helm_rejected "${files[@]}"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "unlabelled, rejected by the profile gate (label it):"; echo "$output"; false; }
}

@test "profile dispatch: the live scenarios that need a release no profile addon deploys are SKIP under a profile" {
  local root="$BATS_TEST_DIRNAME/../../../examples/sample-product-chart/chart-test/scenarios"
  local -a ids=(
    security-secrets-store-csi-live security-external-secrets-live autoscaling-vpa-update-modes
    autoscaling-vpa-hpa-conflict-guard autoscaling-keda-scale-zero observability-servicemonitor-scrape-live)
  rm "$SCENARIOS/first.yaml"
  for id in "${ids[@]}"; do cp "$(find "$root" -name "$id.yaml")" "$SCENARIOS/"; done
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  yq -e '.pass == 0 and .fail == 0 and .skip == 6' "$RUN/result.yaml"
  yq -e '[.scenarios[].status] | all_c(. == "SKIP")' "$RUN/result.yaml"
  for id in "${ids[@]}"; do
    grep -q 'no profile addon installs it' "$RUN"/scenario-"$id"-*/result.yaml
  done
  [ ! -s "$LOG" ]
}

# needs ID NAMESPACE/RELEASE...: add a shared helm preinstall per pair to scenario ID.
needs() {
  local id=$1 pair
  shift
  for pair in "$@"; do
    yq -i ".cluster.preinstall += [{\"kind\": \"helm\", \"chart\": \"x/${pair#*/}\", \"release\": \"${pair#*/}\", \"namespace\": \"${pair%/*}\"}]" "$SCENARIOS/$id.yaml"
  done
}

ENVOY=envoy-gateway-system/envoy-gateway
CERT=cert-manager/cert-manager

# Prints the addons that profile-up installed, in order.
installed_addons() { awk '/^helm upgrade --install / && $4 != "sample" {print $4}' "$LOG"; }

@test "addon derivation: the envoy scenarios enable envoy-gateway and cert-manager without --addons" {
  scenario second
  scenario third
  needs first "$ENVOY"
  needs second "$ENVOY"
  needs third "$ENVOY" "$CERT"
  HELM_ALL_DEPLOYED=1 dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  [[ $output == *"derived addons for profile vanilla: +envoy-gateway,+cert-manager (from 3 scenarios)"* ]]
  [ "$(grep -c 'derived addons for profile' <<<"$output")" -eq 1 ]
  yq -e '.pass == 3 and .fail == 0' "$RUN/result.yaml"
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.cluster_profile == "vanilla" and .enabled_addons == ["envoy-gateway","cert-manager"]'
  [ "$(installed_addons | paste -sd, -)" = envoy-gateway,cert-manager ]
}

@test "addon derivation: a count names only the scenarios that add an addon" {
  scenario second
  needs first "$ENVOY"
  dispatch --profile vanilla --addons +envoy-gateway
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
  needs second "$CERT"
  rm -rf "$REPORTS_DIR"
  dispatch --profile vanilla --addons +envoy-gateway
  [[ $output == *"derived addons for profile vanilla: +cert-manager (from 1 scenarios)"* ]]
}

@test "addon derivation: a preset addon is not derived again" {
  needs first "$CERT"
  HELM_ALL_DEPLOYED=1 dispatch --profile core --run
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
  yq -e '.pass == 1' "$RUN/result.yaml"
  [ "$(installed_addons | paste -sd, -)" = cert-manager,ingress-nginx ]
}

@test "addon derivation: a scenario labelled unsupported_under_profile adds no addon and starts no cluster" {
  needs first "$ENVOY" "$CERT"
  yq -i '.labels.unsupported_under_profile = "the fixture needs the namespace sample"' "$SCENARIOS/first.yaml"
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
  yq -e '.skip == 1 and .pass == 0' "$RUN/result.yaml"
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.enabled_addons == []'
  [ ! -s "$LOG" ]
}

@test "addon derivation: an authored cloud scenario adds no addon" {
  scenario second gke
  needs second "$ENVOY"
  dispatch --include-cloud-native --profile vanilla
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.enabled_addons == []'
}

@test "addon derivation: an explicit -name wins and an explicit +name stays" {
  needs first "$ENVOY" "$CERT"
  HELM_ALL_DEPLOYED=1 dispatch --profile vanilla --addons +traefik,-cert-manager --run
  [ "$status" -eq 0 ]
  [[ $output == *"derived addons for profile vanilla: +envoy-gateway (from 1 scenarios)"* ]]
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.enabled_addons == ["envoy-gateway","traefik"]'
  [ "$(installed_addons | paste -sd, -)" = envoy-gateway,traefik ]
  rm -rf "$REPORTS_DIR"
  dispatch --profile vanilla --addons -cert-manager,-envoy-gateway
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.enabled_addons == []'
}

@test "addon derivation: a release that no addon deploys keeps the gate error" {
  scenario second
  needs first vault/vault
  needs second istio-system/ztunnel
  dispatch --profile vanilla --run
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
  yq -e '.pass == 0 and .fail == 2' "$RUN/result.yaml"
  [[ $output == *"Profile requires a deployed release vault/vault. Select the addon or run without a profile."* ]]
  [[ $output == *"Profile requires a deployed release istio-system/ztunnel. Select the addon or run without a profile."* ]]
  [ -z "$(installed_addons)" ]
}

@test "addon derivation: a derived CNI would conflict, so the gate error stays" {
  needs first kube-system/cilium
  dispatch --profile vanilla
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* && $output != *conflict* ]]
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.enabled_addons == []'
}

@test "addon derivation: a derived addon that conflicts with the profile is skipped with a note" {
  needs first istio-system/istiod
  dispatch --profile mesh-linkerd
  [ "$status" -eq 0 ]
  [[ $output == *"Addon derivation skipped for profile mesh-linkerd:"*"profile conflict"* ]]
  [[ $output != *"derived addons"* ]]
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.enabled_addons == ["linkerd"]'
}

@test "addon derivation: --no-derive-addons restores the old selection" {
  needs first "$ENVOY" "$CERT"
  dispatch --profile vanilla --no-derive-addons --run
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
  [[ $output == *"Profile requires a deployed release"* ]]
  yq -e '.pass == 0 and .fail == 1' "$RUN/result.yaml"
  yq -o=json '.' "$RUN/run-meta.yaml" | jq -e '.enabled_addons == []'
  [ -z "$(installed_addons)" ]
  bash "$DISPATCH" --help | grep -q -- '--no-derive-addons'
}

@test "addon derivation: a run that needs no addon passes the same arguments to profile-up" {
  scenario second
  dispatch --profile core --addons -ingress-nginx,+traefik --run
  [ "$status" -eq 0 ]
  cp "$LOG" "$BATS_TEST_TMPDIR/derive.log"
  cp "$RUN/run-meta.yaml" "$BATS_TEST_TMPDIR/derive.meta"
  rm -rf "$REPORTS_DIR"
  : > "$LOG"
  dispatch --profile core --addons -ingress-nginx,+traefik --no-derive-addons --run
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
  [ -s "$LOG" ]
  cmp "$LOG" "$BATS_TEST_TMPDIR/derive.log"
  diff <(grep -v timestamp_utc "$RUN/run-meta.yaml") <(grep -v timestamp_utc "$BATS_TEST_TMPDIR/derive.meta")
}

@test "addon derivation: the table lists every addon once or more and the cilium pair" {
  run bash -c '. "$1"; addon_release_pairs' _ "$ADDONS_LIB"
  [ "$status" -eq 0 ]
  local addon
  for addon in $(yq -r '.addons[]' "$ADDONS_MATRIX"); do
    printf '%s\n' "$output" | grep -q "^$addon"$'\t'
  done
  printf '%s\n' "$output" | grep -Fx $'envoy-gateway\tenvoy-gateway-system/envoy-gateway'
  printf '%s\n' "$output" | grep -Fx $'cilium\tkube-system/cilium'
  ! printf '%s\n' "$output" | grep -q 'ztunnel'
}

@test "addon derivation: a release in the product namespace is not a shared release" {
  yq -i '.product.namespace = "cert-manager"' "$SCENARIOS/first.yaml"
  needs first "$CERT"
  dispatch --profile vanilla
  [ "$status" -eq 0 ]
  [[ $output != *"derived addons"* ]]
}
