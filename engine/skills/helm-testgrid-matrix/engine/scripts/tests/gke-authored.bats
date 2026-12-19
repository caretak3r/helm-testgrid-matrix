#!/usr/bin/env bats
# Render the sample chart locally. Only the projection check needs Pod data.

setup() {
  set -o pipefail
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PROJECT_DIR="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT_DIR" ] || PROJECT_DIR="$ENGINE/../../../../examples/sample-product-chart"
  export PROJECT_DIR
  GKE="$PROJECT_DIR/chart-test/scenarios/cloud-native/cloud-native-gke"
  export PATH="$BATS_TEST_TMPDIR:$PATH"
  printf '#!/bin/sh\nexit 99\n' > "$BATS_TEST_TMPDIR/kubectl"
  chmod +x "$BATS_TEST_TMPDIR/kubectl"
}

render_variant() {
  local scenario="$GKE-$1.yaml" values
  local args=()
  while IFS= read -r values; do
    args+=(-f "$PROJECT_DIR/$values")
  done < <(yq '[.product.values] | flatten | .[]' "$scenario")
  helm template "$(yq '.product.release' "$scenario")" "$PROJECT_DIR/$(yq '.product.chart' "$scenario")" \
    -n "$(yq '.product.namespace' "$scenario")" "${args[@]}" | yq -o=json | jq -s 'map({key: .kind, value: .}) | from_entries'
}

@test "GKE: all three scenarios stay authored-only and use registered render checks" {
  local variant scenario id type idx
  for variant in workload-identity artifact-registry private-cluster; do
    scenario="$GKE-$variant.yaml"
    id="cloud-native-gke-$variant"
    yq -e ".id == \"$id\" and .tier == \"authored-only\" and .cluster.provider == \"gke\" and
      .category == \"cloud-native\" and .integration == \"gke-$variant\" and .product.set == null" "$scenario"
    case "$variant" in
      workload-identity) type=serviceaccount-annotations ;;
      artifact-registry) type=imagepullsecrets-present ;;
      private-cluster) type=network-policy ;;
    esac
    idx=$(yq ".asserts[] | select(.type == \"$type\" and .source == \"rendered\") | key" "$scenario")
    [[ "$idx" =~ ^[0-9]+$ ]]
    bash "$ENGINE/asserts/$type.sh" "$scenario" "$idx"
  done
}

@test "GKE: the workload uses the annotated account without a competing preinstall" {
  yq -e '.cluster.preinstall == null' "$GKE-workload-identity.yaml"
  render_variant workload-identity | jq -e '
    .ServiceAccount.metadata.name == "helm-testgrid-matrix-gke-sa" and
    .ServiceAccount.metadata.annotations["iam.gke.io/gcp-service-account"] == "<REPLACE_WITH_GCP_SA_EMAIL>" and
    .Deployment.spec.template.spec.serviceAccountName == .ServiceAccount.metadata.name'
}

@test "GKE: the projection check requires a mounted token on every matching Pod" {
  local scenario="$GKE-workload-identity.yaml" idx mutation
  idx=$(yq '.asserts[] | select(.type == "smoke-script") | key' "$scenario")
  export RELEASE=sample NAMESPACE=sample KUBE_CONTEXT=stub PODS="$BATS_TEST_TMPDIR/pods.json"
  cat > "$BATS_TEST_TMPDIR/kubectl" <<'EOF'
#!/bin/sh
[ "$*" = "--context stub -n sample get pods -l app=sample -o json" ] || exit 98
cat "$PODS"
EOF
  cat > "$PODS" <<'EOF'
{"items":[{"spec":{
  "serviceAccountName":"helm-testgrid-matrix-gke-sa",
  "volumes":[{"name":"identity","projected":{"sources":[{"serviceAccountToken":{"path":"token","expirationSeconds":3600}}]}}],
  "containers":[{"name":"app","volumeMounts":[{"name":"identity","mountPath":"/var/run/secrets/kubernetes.io/serviceaccount","readOnly":true}]}]
}}]}
EOF
  run bash "$ENGINE/asserts/smoke-script.sh" "$scenario" "$idx"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L1"* ]]
  for mutation in '.items = []' '.items[0].spec.serviceAccountName = "default"' \
    '.items[0].spec.hostNetwork = true' '.items[0].spec.containers[0].volumeMounts[0].readOnly = false' \
    '.items[0].spec.containers[0].volumeMounts[0].subPath = "ca.crt"' \
    '.items[0].spec.volumes[0].projected.sources = [{"configMap":{}}]' \
    '.items += .items | .items[1].spec.containers[0].volumeMounts[0].name = "other"'; do
    jq "$mutation" "$PODS" > "$PODS.bad"
    run env PODS="$PODS.bad" bash "$ENGINE/asserts/smoke-script.sh" "$scenario" "$idx"
    [ "$status" -ne 0 ]
  done
}

@test "GKE: Artifact Registry pulls use neither Pod nor ServiceAccount pull secrets" {
  for variant in artifact-registry private-cluster; do
    render_variant "$variant" | jq -e '
      .Deployment.spec.template.spec as $pod |
      ($pod.containers[0].image | startswith("us-central1-docker.pkg.dev/<REPLACE_WITH_PROJECT_ID>/<REPLACE_WITH_REPOSITORY>/nginx:")) and
      .ServiceAccount != null and $pod.serviceAccountName == .ServiceAccount.metadata.name and
      $pod.imagePullSecrets == null and .ServiceAccount.imagePullSecrets == null'
  done
}

@test "GKE: private nodes and endpoint pair with egress isolation for the sample Pods" {
  local config
  config=$(yq '.cluster.config' "$GKE-private-cluster.yaml")
  yq -e '.ipAllocationPolicy.useIpAliases == true and .privateClusterConfig.enablePrivateNodes == true and
    .privateClusterConfig.enablePrivateEndpoint == true' "$PROJECT_DIR/$config"
  render_variant private-cluster | jq -e '
    .NetworkPolicy.spec as $policy |
    $policy.podSelector.matchLabels == {"app": .Deployment.spec.template.metadata.labels.app} and
    $policy.policyTypes == ["Egress"] and ($policy.egress | length == 0)'
}
