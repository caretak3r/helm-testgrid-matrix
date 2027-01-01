#!/usr/bin/env bash
# Sourced by profile-up.sh. Keep chart dependencies in install order.
declare -A chart repo version namespace

# queue_chart RELEASE NAMESPACE [CATALOG_KEY [COMPANION_CHART]]
queue_chart() {
  local release=$1 key=${3:-$1} entry name url pin
  entry=$(jq -er --arg key "$key" '
    .preinstalls[$key] | [.chart, .repo, .version]
    | select(all(.[]; type == "string" and length > 0))
    | select(.[2] | test("^v?[0-9]+([.][0-9]+){1,2}([-+][0-9A-Za-z.-]+)?$"))
    | @tsv' <<<"$versions") || {
      echo "Missing or invalid preinstall pin for $key" >&2
      return 1
    }
  IFS=$'\t' read -r name url pin <<<"$entry"
  chart[$release]=${4:-$name}
  repo[$release]=$url
  version[$release]=$pin
  namespace[$release]=$2
  releases+=("$release")
}

# Prints "<namespace>/<release>" of the cilium CNI. install-cilium.sh owns the pair
# (cluster-up installs cilium; queue_addon only checks its CRD).
cilium_release_pair() (
  export CTS_CILIUM_PAIR_ONLY=1
  . "${BASH_SOURCE[0]%/*}/install-cilium.sh" || exit 1
  printf '%s/%s\n' "$CILIUM_NAMESPACE" "$CILIUM_RELEASE"
)

queue_addon() {
  local addon=$1 ns=$1 mode=$2
  case "$addon" in
    cilium)
      required_crds+=(ciliumnetworkpolicies.cilium.io)
      return 0 ;; # cluster-up installs this in kube-system.
    istio)
      ns=istio-system
      queue_chart istio-base "$ns"
      queue_chart istiod "$ns"
      if [[ $mode == ambient ]]; then
        queue_chart istio-cni "$ns" istiod cni
        queue_chart ztunnel "$ns" istiod ztunnel
      fi
      required_crds+=(virtualservices.networking.istio.io)
      webhooks+=("$ns") ;;
    linkerd)
      # The stable-channel sample uses a separate CRD chart pin.
      if ! jq -e '.preinstalls | has("linkerd-crds")' <<<"$versions" >/dev/null; then
        echo "No linkerd-crds pin. Using the sample pin 1.8.0." >&2
        versions=$(jq '.preinstalls["linkerd-crds"] =
          {chart:"linkerd-crds", repo:.preinstalls.linkerd.repo, version:"1.8.0"}' <<<"$versions")
      fi
      queue_chart linkerd-crds "$ns"
      queue_chart linkerd-control-plane "$ns" linkerd
      required_crds+=(serviceprofiles.linkerd.io)
      webhooks+=("$ns") ;;
    *)
      case "$addon" in
        cert-manager) required_crds+=(certificates.cert-manager.io) ;;
        ingress-nginx)
          if ! jq -e '.preinstalls | has("ingress-nginx")' <<<"$versions" >/dev/null; then
            echo "No ingress-nginx pin. Using the sample pin 4.10.0." >&2
            versions=$(jq '.preinstalls["ingress-nginx"] = {chart:"ingress-nginx",
              repo:"https://kubernetes.github.io/ingress-nginx", version:"4.10.0"}' <<<"$versions")
          fi ;;
        traefik) required_crds+=(ingressroutes.traefik.io) ;;
        kong) required_crds+=(kongplugins.configuration.konghq.com) ;;
        contour) required_crds+=(httpproxies.projectcontour.io) ;;
        envoy-gateway) ns=envoy-gateway-system; required_crds+=(gateways.gateway.networking.k8s.io) ;;
        metallb) ns=metallb-system; required_crds+=(ipaddresspools.metallb.io) ;;
        gatekeeper) ns=gatekeeper-system; required_crds+=(constrainttemplates.templates.gatekeeper.sh) ;;
        kyverno) required_crds+=(clusterpolicies.kyverno.io) ;;
        *) echo "No installer for $addon" >&2; return 1 ;;
      esac
      case "$addon" in
        cert-manager|ingress-nginx|metallb|gatekeeper|kyverno) webhooks+=("$ns") ;;
      esac
      queue_chart "$addon" "$ns" ;;
  esac
  namespaces+=("$ns")
}

# Prints "<addon><TAB><namespace>/<release>" for each Helm release that an addon in
# profiles/addons.yaml deploys, from the same queue_addon as profile-up.sh (one table
# for the install and for dispatch's addon derivation). Istio lists its sidecar releases.
addon_release_pairs() (
  local addon
  local -a releases namespaces required_crds webhooks
  local versions='{"preinstalls":{"linkerd":{},"linkerd-crds":{},"ingress-nginx":{}}}' # pins only need to exist
  queue_chart() { printf '%s\t%s/%s\n' "$addon" "$2" "$1"; }
  while IFS= read -r addon; do
    queue_addon "$addon" sidecar || exit 1
    [[ $addon != cilium ]] || printf 'cilium\t%s\n' "$(cilium_release_pair)"
  done < <(yq -r '.addons[]' "${BASH_SOURCE[0]%/*}/../../profiles/addons.yaml")
)

# Generate an ephemeral issuer for this cluster only. Pass paths to Helm.
linkerd_identity() (
  umask 077
  cd "$1" || exit 1
  openssl ecparam -name prime256v1 -genkey -noout -out root.key
  openssl req -x509 -new -key root.key -days 2 -subj /CN=root.linkerd.cluster.local -out root.crt
  openssl ecparam -name prime256v1 -genkey -noout -out issuer.key
  openssl pkcs8 -topk8 -nocrypt -in issuer.key -out issuer.pem
  openssl req -new -key issuer.key -subj /CN=identity.linkerd.cluster.local -out issuer.csr
  printf '%s\n' 'basicConstraints=critical,CA:TRUE,pathlen:0' 'keyUsage=critical,keyCertSign,cRLSign' > issuer.cnf
  openssl x509 -req -in issuer.csr -CA root.crt -CAkey root.key -CAcreateserial \
    -days 1 -extfile issuer.cnf -out issuer.crt
)

install_chart() {
  local release=$1 mode=$2 context=$3 work=$4
  local -a values=() chart_ref=("${chart[$release]}" --repo "${repo[$release]}")
  # An OCI registry has no index: the chart reference carries the registry path and --repo is invalid.
  if [[ ${repo[$release]} == oci://* ]]; then chart_ref=("${repo[$release]%/}/${chart[$release]}"); fi
  case "$release" in
    cert-manager) values+=(--set crds.enabled=true) ;;
    ingress-nginx) values+=(--set controller.service.type=NodePort) ;;
    traefik) values+=(--set service.type=NodePort --set ingressClass.isDefaultClass=false) ;;
    kong) values+=(--set gateway.proxy.type=NodePort) ;;
    contour) values+=(--set envoy.service.type=NodePort) ;;
    istiod|istio-cni)
      if [[ $mode == ambient ]]; then values+=(--set profile=ambient); fi ;;
    linkerd-control-plane)
      linkerd_identity "$work"
      values+=(--set-file "identityTrustAnchorsPEM=$work/root.crt"
               --set-file "identity.issuer.tls.crtPEM=$work/issuer.crt"
               --set-file "identity.issuer.tls.keyPEM=$work/issuer.pem") ;;
  esac
  # Private repo list and index cache: a stale entry in the host's repo list
  # makes Helm 4 fail with "no cached repo found". $work is removed on exit.
  mkdir -p "$work/helm/cache"
  HELM_REPOSITORY_CONFIG=$work/helm/repositories.yaml HELM_REPOSITORY_CACHE=$work/helm/cache \
  helm upgrade --install "$release" "${chart_ref[@]}" \
    --version "${version[$release]}" --kube-context "$context" \
    --namespace "${namespace[$release]}" --create-namespace --wait --wait-for-jobs --timeout 5m "${values[@]}"
}

# Exercise admission rules that do not match an ordinary Pod.
probe_webhook() {
  case "$1" in
    cert-manager)
      kubectl_ctx --request-timeout=15s -n default create --dry-run=server -f - <<'YAML'
apiVersion: cert-manager.io/v1
kind: Issuer
metadata: {name: profile-probe}
spec: {selfSigned: {}}
YAML
      ;;
    ingress-nginx)
      kubectl_ctx --request-timeout=15s -n default create ingress profile-probe --class=nginx \
        --rule='profile.test/*=profile-probe:80' --dry-run=server ;;
    gatekeeper-system)
      kubectl_ctx --request-timeout=15s create --dry-run=server -f "$2/gatekeeper/templates/k8spspprivilegedcontainer.yaml" ;;
    kyverno)
      kubectl_ctx --request-timeout=15s create --dry-run=server -f "$2/kyverno/pss-baseline.yaml" ;;
    metallb-system)
      kubectl_ctx --request-timeout=15s -n metallb-system create --dry-run=server -f - <<'YAML'
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata: {name: profile-probe}
spec: {addresses: ["192.0.2.240-192.0.2.250"]}
YAML
      ;;
    istio-system)
      kubectl_ctx --request-timeout=15s -n default create --dry-run=server -f - <<'YAML'
apiVersion: networking.istio.io/v1
kind: DestinationRule
metadata: {name: profile-probe}
spec: {host: profile-probe.default.svc.cluster.local}
YAML
      ;;
    linkerd)
      kubectl_ctx --request-timeout=15s -n default run profile-linkerd --image=registry.k8s.io/pause:3.10 \
        --annotations=linkerd.io/inject=enabled --restart=Never --dry-run=server ;;
    *) echo "No admission probe for $1" >&2; return 1 ;;
  esac
}
