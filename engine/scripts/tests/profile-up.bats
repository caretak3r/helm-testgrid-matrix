#!/usr/bin/env bats
# Exercise the real profile validator, cluster lifecycle and Cilium installer.
# All cluster, chart and identity operations terminate at logging stubs.

setup() {
  bats_require_minimum_version 1.5.0
  UP="$BATS_TEST_DIRNAME/../profile-up.sh"
  export CLUSTER_NAME=helm-testgrid-matrix-profile-test
  export PROJECT_DIR="$BATS_TEST_TMPDIR/project with spaces"
  export LOG="$BATS_TEST_TMPDIR/calls" TMPDIR="$BATS_TEST_TMPDIR/tmp"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  unset FAIL_AT FAIL_ONCE KIND_EXPERIMENTAL_PROVIDER NO_CRDS NO_WEBHOOK EXISTING
  export WAIT_BACKOFF_SLEEP_CMD=true
  mkdir -p "$PROJECT_DIR/chart-test" "$BATS_TEST_TMPDIR/bin" "$TMPDIR"
  cat > "$BATS_TEST_TMPDIR/bin/stub" <<'STUB'
#!/usr/bin/env bash
set -eu
cmd="${0##*/} $*"
echo "$cmd" >> "$LOG"
if [[ ${0##*/} == helm ]]; then
  echo "${HELM_REPOSITORY_CONFIG:-}|${HELM_REPOSITORY_CACHE:-}|$([[ -d ${HELM_REPOSITORY_CACHE:-/nonexistent} ]] && echo dir)" >> "$LOG.helmenv"
  # Any repo add/update outside a private dir would change the host's list.
  if [[ $* == repo\ * && ${HELM_REPOSITORY_CONFIG:-} != "$TMPDIR/"* ]]; then
    echo "$cmd" >> "$LOG.hostmut"
    exit 7
  fi
fi
if [[ -n ${FAIL_AT:-} && "$cmd" == *"$FAIL_AT"* ]]; then exit 9; fi
if [[ -n ${FAIL_ONCE:-} && "$cmd" == *"$FAIL_ONCE"* && ! -f $LOG.retried ]]; then
  touch "$LOG.retried"
  exit 9
fi
case "$cmd" in
  "docker inspect "*) echo 172.18.0.2 ;;
  "kind get clusters") echo "${EXISTING:-}" ;;
  "kind create cluster "*)
    if [[ ${EXISTING:-} == "$CLUSTER_NAME" ]]; then exit 1; fi
    while (( $# )); do
      if [[ $1 == --config ]]; then
        [[ $2 == "$TMPDIR/"* ]]
        cat "$2" > "$LOG.kind"
      fi
      shift
    done ;;
  "kubectl config current-context") echo original ;;
  "kubectl "*"get ds cilium") exit 1 ;;
  "kubectl "*"get crd -o name")
    [[ ${NO_CRDS:-} == 1 ]] && exit 0
    for crd in certificates.cert-manager.io virtualservices.networking.istio.io \
      ciliumnetworkpolicies.cilium.io serviceprofiles.linkerd.io ipaddresspools.metallb.io \
      clusterpolicies.kyverno.io constrainttemplates.templates.gatekeeper.sh \
      ingressroutes.traefik.io kongplugins.configuration.konghq.com \
      httpproxies.projectcontour.io gateways.gateway.networking.k8s.io; do
      echo "customresourcedefinition.apiextensions.k8s.io/$crd"
    done ;;
  "kubectl "*"webhookconfigurations"*"-o json")
    printf '%s\n' cert-manager ingress-nginx istio-system linkerd metallb-system \
      gatekeeper-system kyverno kong | jq -Rn --arg skip "${NO_WEBHOOK:-}" \
      '{items:[inputs | select(. != $skip) | {webhooks:[{clientConfig:{service:{namespace:.}}}]}]}' ;;
  "kubectl "*"--dry-run=server"*"-f -") cat >> "$LOG.probes" ;;
  "kubectl "*"--dry-run=server"*"-f /"*) cat "${!#}" >> "$LOG.probes" ;;
  "openssl "*)
    while (( $# )); do
      if [[ $1 == -out ]]; then echo fixture > "$2"; exit 0; fi
      shift
    done
    exit 1 ;;
  "helm upgrade --install linkerd-control-plane "*)
    for arg in "$@"; do
      case "$arg" in
        *=/*)
          [[ ${arg#*=} == "$TMPDIR/"* ]]
          test -s "${arg#*=}" ;;
      esac
    done ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/stub"
  for tool in docker kind kubectl helm openssl; do
    ln -s stub "$BATS_TEST_TMPDIR/bin/$tool"
  done
}

teardown() {
  [ -z "$(ls -A "$TMPDIR")" ]
}

boot() {
  run --separate-stderr bash "$UP" "$@"
}

infra_error() {
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  [[ "$stderr" == *INFRA_ERROR* && "$stderr" == *"$1"* ]]
}

@test "profile-up: help, conflicts, unsafe cluster names and missing pins never touch kind" {
  boot --help
  [ "$status" -eq 0 ]
  [[ "$output" == *Usage* ]]
  boot --profile mesh-linkerd --addons istio
  infra_error conflict
  CLUSTER_NAME=production boot --profile vanilla
  infra_error CLUSTER_NAME
  echo 'preinstalls: {kyverno: {version: ""}}' > "$PROJECT_DIR/chart-test/versions.yaml"
  boot --profile vanilla --addons kyverno
  infra_error kyverno
  echo 'cni: {cilium: {version: latest}}' > "$PROJECT_DIR/chart-test/versions.yaml"
  boot --profile cni-cilium
  infra_error cilium
  [ ! -e "$LOG" ]
}

@test "profile-up: vanilla ignores inherited provider, CNI and config and tolerates zero CRDs" {
  export PROVIDER=gke CTS_CNI=cilium KIND_CONFIG=/unexpected NO_CRDS=1
  boot --profile vanilla
  [ "$status" -eq 0 ]
  jq -e '.cluster_profile == "vanilla" and .enabled_addons == []' <<<"$output"
  version=$(yq '.kubernetes.kind' "$BATS_TEST_DIRNAME/../../defaults/versions.yaml")
  grep -F "kind create cluster --name $CLUSTER_NAME --wait 60s --image kindest/node:$version" "$LOG"
  grep -F "kubectl --context kind-$CLUSTER_NAME wait --for=condition=Ready nodes --all" "$LOG"
  grep -F "kubectl --context kind-$CLUSTER_NAME -n kube-system wait --for=condition=Ready pods" "$LOG"
  grep -F -- '--dry-run=server' "$LOG"
  run -1 grep -E '^helm |Established|--config |kind delete' "$LOG"
}

@test "profile-up: core installs pinned charts, waits for pods and CRDs, then probes admission" {
  boot --profile core
  [ "$status" -eq 0 ]
  jq -e '.enabled_addons == ["cert-manager","ingress-nginx"]' <<<"$output"
  version=$(yq '.preinstalls.cert-manager.version' "$BATS_TEST_DIRNAME/../../defaults/versions.yaml")
  grep -F "helm upgrade --install cert-manager cert-manager --repo https://charts.jetstack.io --version $version" "$LOG" | grep -F 'crds.enabled=true'
  grep -F 'helm upgrade --install ingress-nginx ingress-nginx --repo https://kubernetes.github.io/ingress-nginx --version 4.10.0' "$LOG" | grep -F 'controller.service.type=NodePort'
  [[ "$stderr" == *'sample pin 4.10.0'* ]]
  [ "$(grep -c -- "--kube-context kind-$CLUSTER_NAME .*--wait" "$LOG")" -eq 2 ]
  for ns in cert-manager ingress-nginx; do
    grep -F -- "-n $ns wait --for=condition=Ready pods" "$LOG" | grep -F 'status.phase!=Succeeded'
  done
  grep -F 'wait --for=condition=Established crd --all' "$LOG"
  grep -F 'Issuer' "$LOG.probes"
  grep -F 'create ingress' "$LOG" | grep -F -- '--dry-run=server'
  awk '/wait --for=condition=Established/ {ready=1} /--dry-run=server/ && !ready {exit 1}' "$LOG"
}

@test "profile-up: project pins override defaults, toggles remove releases and duplicates" {
  cat > "$PROJECT_DIR/chart-test/versions.yaml" <<'YAML'
kubernetes: {kind: v1.35.1}
preinstalls:
  ingress-nginx: {chart: controller, repo: "https://example.test/charts", version: "5.1.2"}
YAML
  boot --profile core --addons -cert-manager,ingress-nginx
  [ "$status" -eq 0 ]
  grep -F 'kindest/node:v1.35.1' "$LOG"
  grep -F 'helm upgrade --install ingress-nginx controller --repo https://example.test/charts --version 5.1.2' "$LOG"
  [ "$(grep -c '^helm ' "$LOG")" -eq 1 ]
  run -1 grep -F 'cert-manager' "$LOG"
}

@test "profile-up: Cilium disables kindnet and kube-proxy and installs once before node readiness" {
  echo 'cni: {cilium: {version: "1.22.3"}}' > "$PROJECT_DIR/chart-test/versions.yaml"
  boot --profile cni-cilium --addons kyverno
  [ "$status" -eq 0 ]
  yq -e '.networking.disableDefaultCNI == true and .networking.kubeProxyMode == "none"' "$LOG.kind"
  run -1 grep 'kind create .*--wait' "$LOG"
  [ "$(grep -c 'helm upgrade --install cilium .*--version 1.22.3' "$LOG")" -eq 1 ]
  awk '/--install cilium / {c=NR} /Ready nodes/ {r=NR} /--install kyverno / {k=NR}
       END {exit !(c && c<r && r<k)}' "$LOG"
}

@test "profile-up: Cilium uses the installer's pin without overrides and blocks on a failed rollout" {
  FAIL_AT='rollout status ds/cilium' boot --profile cni-cilium --addons traefik
  infra_error kind
  grep -F 'helm upgrade --install cilium cilium --repo https://helm.cilium.io' "$LOG" | grep -F -- '--version 1.19.4'
  grep -Fx "kind delete cluster --name $CLUSTER_NAME" "$LOG"
  run -1 grep -E 'install traefik|--dry-run=server' "$LOG"
}

@test "profile-up: sidecar and ambient use distinct ordered Istio component sets" {
  boot --profile mesh-istio-sidecar
  [ "$status" -eq 0 ]
  [ "$(awk '/^helm upgrade/ {print $4}' "$LOG")" = $'istio-base\nistiod' ]
  run -1 grep -F 'profile=ambient' "$LOG"
  : > "$LOG"
  boot --profile mesh-istio-ambient
  [ "$status" -eq 0 ]
  [ "$(awk '/^helm upgrade/ {print $4}' "$LOG")" = $'istio-base\nistiod\nistio-cni\nztunnel' ]
  [ "$(grep -c 'profile=ambient' "$LOG")" -eq 2 ]
  [ "$(grep -c -- '--namespace istio-system' "$LOG")" -eq 4 ]
}

@test "profile-up: Linkerd CRDs precede the control plane with temporary identity files" {
  boot --profile mesh-linkerd
  [ "$status" -eq 0 ]
  [ "$(awk '/^helm upgrade/ {print $4}' "$LOG")" = $'linkerd-crds\nlinkerd-control-plane' ]
  grep -F -- '--set-file identityTrustAnchorsPEM=' "$LOG"
  grep -F -- '--set-file identity.issuer.tls.keyPEM=' "$LOG"
  grep -F 'helm upgrade --install linkerd-crds linkerd-crds' "$LOG" | grep -F -- '--version 1.8.0'
}

@test "profile-up: each remaining addon has a pinned install and a namespace readiness check" {
  boot --addons traefik,kong,contour,envoy-gateway,metallb,gatekeeper,kyverno
  [ "$status" -eq 0 ]
  for addon in traefik kong contour envoy-gateway metallb gatekeeper kyverno; do
    version=$(NAME="$addon" yq '.preinstalls[strenv(NAME)].version' "$BATS_TEST_DIRNAME/../../defaults/versions.yaml")
    grep -F "helm upgrade --install $addon " "$LOG" | grep -F -- "--version $version "
  done
  for ns in traefik kong contour envoy-gateway-system metallb-system gatekeeper-system kyverno; do
    grep -F -- "-n $ns wait --for=condition=Ready pods" "$LOG"
  done
  grep -F 'kind: IPAddressPool' "$LOG.probes"
  grep -F 'kind: ConstraintTemplate' "$LOG.probes"
  grep -F 'kind: ClusterPolicy' "$LOG.probes"
}

@test "profile-up: an oci:// pin installs by registry path without --repo; other pins keep --repo" {
  boot --addons envoy-gateway,traefik
  [ "$status" -eq 0 ]
  version=$(yq '.preinstalls.envoy-gateway.version' "$BATS_TEST_DIRNAME/../../defaults/versions.yaml")
  grep -Fx "helm upgrade --install envoy-gateway oci://docker.io/envoyproxy/gateway-helm --version $version --kube-context kind-$CLUSTER_NAME --namespace envoy-gateway-system --create-namespace --wait --wait-for-jobs --timeout 5m" "$LOG"
  grep -F 'helm upgrade --install traefik traefik --repo https://traefik.github.io/charts --version' "$LOG"
  cat > "$PROJECT_DIR/chart-test/versions.yaml" <<'YAML'
preinstalls:
  kyverno: {chart: kyverno-oci, repo: "oci://example.test/charts/", version: "3.3.1"}
YAML
  : > "$LOG"
  boot --addons kyverno
  [ "$status" -eq 0 ]
  grep -F 'helm upgrade --install kyverno oci://example.test/charts/kyverno-oci --version 3.3.1 ' "$LOG"
  [ "$(grep -c -- '--repo' "$LOG")" -eq 0 ]
}

@test "profile-up: failed creation never installs charts or deletes a pre-existing cluster" {
  EXISTING="$CLUSTER_NAME" boot --profile core
  infra_error kind
  grep -F "kind create cluster --name $CLUSTER_NAME" "$LOG"
  run -1 grep -E '^helm |kind delete|--dry-run=server' "$LOG"
}

@test "profile-up: a failed install stops the next addon and skips admission" {
  FAIL_AT='--install cert-manager' boot --profile core
  infra_error cert-manager
  [ "$(grep -Fxc "kind delete cluster --name $CLUSTER_NAME" "$LOG")" -eq 1 ]
  run -1 grep -E 'install ingress-nginx|--dry-run=server' "$LOG"
}

@test "profile-up: node and pod timeouts abort before any admission check" {
  FAIL_AT='Ready nodes' boot --profile core
  infra_error nodes
  FAIL_AT='-n ingress-nginx wait' boot --profile core
  infra_error ingress-nginx
  run -1 grep -F -- '--dry-run=server' "$LOG"
}

@test "profile-up: missing or unestablished CRDs fail closed before admission" {
  NO_CRDS=1 boot --profile core
  infra_error certificates.cert-manager.io
  FAIL_AT='condition=Established' boot --profile core
  infra_error CRD
  FAIL_AT='get crd -o name' boot --profile core
  infra_error CRD
  run -1 grep -F -- '--dry-run=server' "$LOG"
}

@test "profile-up: missing webhook registration and rejected server dry-runs are infrastructure errors" {
  NO_WEBHOOK=cert-manager boot --profile core
  infra_error cert-manager
  FAIL_AT='create --dry-run=server -f -' boot --profile core
  infra_error cert-manager
  FAIL_AT='create ingress' boot --profile core
  infra_error ingress-nginx
  [ "$(grep -c 'create ingress' "$LOG")" -eq 5 ]
  FAIL_AT='--dry-run=server' boot --profile vanilla
  infra_error admission
}

@test "profile-up: a delayed webhook or admission endpoint can recover before the gate opens" {
  FAIL_ONCE=webhookconfigurations boot --profile core
  [ "$status" -eq 0 ]
  [ "$(grep -c webhookconfigurations "$LOG")" -eq 2 ]
  mv -f "$LOG.retried" "$LOG.discovered"
  : > "$LOG"
  FAIL_ONCE='create ingress' boot --profile core
  [ "$status" -eq 0 ]
  [ "$(grep -c 'create ingress' "$LOG")" -eq 2 ]
  run -1 grep -F 'kind delete' "$LOG"
}

# Both repo-state variables must point inside the run's private work dir.
assert_private_helm_state() {
  local cfg cache made
  [ -s "$LOG.helmenv" ]
  while IFS='|' read -r cfg cache made; do
    [[ $cfg == "$TMPDIR/profile-up."*/helm/repositories.yaml ]]
    [[ $cache == "$TMPDIR/profile-up."*/helm/cache ]]
    [ "$made" = dir ]
    [ ! -e "${cfg%/*}" ]
  done < "$LOG.helmenv"
}

@test "profile-up: addon installs use a private Helm repo list and drop it after success" {
  export HELM_REPOSITORY_CONFIG=/host/repositories.yaml HELM_REPOSITORY_CACHE=/host/cache
  boot --profile core
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$LOG.helmenv")" -eq 2 ]
  assert_private_helm_state
  [ "$HELM_REPOSITORY_CONFIG" = /host/repositories.yaml ]
}

# Cilium is installed by a child script: it needs its own private state, and
# must not run `helm repo add` against the host list.
assert_cilium_private_helm_state() {
  local cfg cache made
  [ "$(grep -c 'upgrade --install cilium ' "$LOG")" -eq 1 ]
  [ ! -e "$LOG.hostmut" ]
  run -1 grep -E '^helm repo ' "$LOG"
  # First helm call is the Cilium install (before any addon).
  IFS='|' read -r cfg cache made < "$LOG.helmenv"
  [[ $cfg == "$TMPDIR/install-cilium."*/repositories.yaml ]]
  [[ $cache == "$TMPDIR/install-cilium."*/cache ]]
  [ "$made" = dir ]
  [ "$cfg" != /host/repositories.yaml ]
  [ ! -e "${cfg%/*}" ]
}

@test "profile-up: Cilium install uses a private Helm repo list and drops it after success" {
  export HELM_REPOSITORY_CONFIG=/host/repositories.yaml HELM_REPOSITORY_CACHE=/host/cache
  boot --profile cni-cilium
  [ "$status" -eq 0 ]
  assert_cilium_private_helm_state
  [ "$HELM_REPOSITORY_CONFIG" = /host/repositories.yaml ]
}

@test "profile-up: the private Cilium Helm repo list is dropped after a failed install" {
  export HELM_REPOSITORY_CONFIG=/host/repositories.yaml HELM_REPOSITORY_CACHE=/host/cache
  FAIL_AT='--install cilium' boot --profile cni-cilium
  infra_error kind
  assert_cilium_private_helm_state
}

@test "profile-up: the private Helm repo list is dropped after a failed install" {
  export HELM_REPOSITORY_CONFIG=/host/repositories.yaml HELM_REPOSITORY_CACHE=/host/cache
  FAIL_AT='--install ingress-nginx' boot --profile core
  infra_error ingress-nginx
  [ "$(wc -l < "$LOG.helmenv")" -eq 2 ]
  assert_private_helm_state
}
