#!/usr/bin/env bats
# Render the sample chart locally and simulate Kubernetes status for smoke checks.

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

gateway_bundle() {
  local scenario="$GKE-$1.yaml" manifest
  local files=()
  while IFS= read -r manifest; do
    files+=("$PROJECT_DIR/$manifest")
  done < <(yq '.cluster.preinstall[].path' "$scenario")
  yq -o=json '.' "${files[@]}" | jq -se '
    select((map(.kind) | sort) == ["GCPBackendPolicy", "Gateway", "HealthCheckPolicy"]) |
    map({key: .kind, value: .}) | from_entries'
}

@test "GKE: each authored Gateway and both policies bind to the chart route and Service" {
  local variant scenario chart
  for variant in gateway-controller gateway-internal; do
    scenario="$GKE-$variant.yaml"
    yq -o=json '.' "$scenario" | jq -e --arg variant "$variant" '
      .product.namespace as $ns |
      .id == ("cloud-native-gke-" + $variant) and .tier == "authored-only" and
      .cluster.provider == "gke" and .category == "cloud-native" and .product.set == null and
      all(.cluster.preinstall[]; .kind == "raw_manifest" and .namespace == $ns) and
      any(.asserts[]; .type == "smoke-script" and .path == "chart-test/assertions/cloud-native/gke/gateway-controller.sh")'
    chart=$(render_variant "$variant")
    gateway_bundle "$variant" | jq -e --argjson chart "$chart" '
      $chart.Service as $svc | $chart.HTTPRoute.spec as $route |
      .Gateway as $gw | .HealthCheckPolicy.spec.default.config as $check |
      all(.[]; .metadata.namespace == null) and
      $gw.apiVersion == "gateway.networking.k8s.io/v1" and
      $gw.metadata.name == "sample-gateway" and $svc.spec.ports[0].port == 80 and
      $gw.spec.listeners[0].allowedRoutes.namespaces.from == "Same" and
      $route.parentRefs == [{name:$gw.metadata.name, sectionName:$gw.spec.listeners[0].name}] and
      $route.rules[0].backendRefs == [{name:$svc.metadata.name, port:$svc.spec.ports[0].port}] and
      $svc.metadata.annotations["cloud.google.com/neg"] == null and
      all(.GCPBackendPolicy, .HealthCheckPolicy;
        .apiVersion == "networking.gke.io/v1" and
        .spec.targetRef == {group:"", kind:"Service", name:$svc.metadata.name}) and
      $check.type == "HTTP" and $check.httpHealthCheck.portSpecification == "USE_FIXED_PORT" and
      $check.httpHealthCheck.port == $svc.spec.ports[0].targetPort and
      $check.httpHealthCheck.requestPath == $chart.Deployment.spec.template.spec.containers[0].readinessProbe.httpGet.path'
  done
}

@test "GKE: global HTTPS uses Cloud Armor and IAP with an external client secret reference" {
  gateway_bundle gateway-controller | jq -e '
    .Gateway.spec.gatewayClassName == "gke-l7-global-external-managed" and
    (.Gateway.spec.listeners[0] | .protocol == "HTTPS" and .port == 443 and
      .tls.mode == "Terminate" and (.tls.options["networking.gke.io/pre-shared-certs"] | length > 0)) and
    (.GCPBackendPolicy.spec.default | .securityPolicy == "sample-gateway-armor" and
      .timeoutSec == 40 and .sessionAffinity.type == "CLIENT_IP" and
      .iap == {enabled:true, clientID:"<REPLACE_WITH_OAUTH_CLIENT_ID>", oauth2ClientSecret:{name:"sample-gateway-iap"}})'
}

@test "GKE: regional internal Gateway uses a separate namespace and backend policy" {
  [ "$(yq '.product.namespace' "$GKE-gateway-controller.yaml")" != "$(yq '.product.namespace' "$GKE-gateway-internal.yaml")" ]
  gateway_bundle gateway-internal | jq -e '
    .Gateway.spec.gatewayClassName == "gke-l7-rilb" and
    (.Gateway.spec.listeners[0] | .protocol == "HTTP" and .port == 80) and
    (.GCPBackendPolicy.spec.default | .timeoutSec == 40 and .iap == null and .securityPolicy == null)'
}

@test "GKE: require a programmed Gateway and positive health feedback for every Pod in the Service NEG" {
  local scenario="$GKE-gateway-controller.yaml" idx mutation
  idx=$(yq '.asserts[] | select(.type == "smoke-script") | key' "$scenario")
  export RELEASE=sample NAMESPACE=sample KUBE_CONTEXT=stub STATE="$BATS_TEST_TMPDIR/state.json"
  cat > "$BATS_TEST_TMPDIR/kubectl" <<'EOF'
#!/bin/sh
case "$*" in
  "--context stub -n sample get gateway sample-gateway -o json") jq .gateway "$STATE" ;;
  "--context stub -n sample get service sample -o json") jq .service "$STATE" ;;
  "--context stub -n sample get pods -l app=sample -o json") jq .pods "$STATE" ;;
  *) exit 98 ;;
esac
EOF
  cat > "$STATE" <<'EOF'
{
  "gateway":{"status":{"addresses":[{"value":"192.0.2.1"}],"conditions":[{"type":"Programmed","status":"True"}]}},
  "service":{"metadata":{"annotations":{"cloud.google.com/neg-status":"{\"network_endpoint_groups\":{\"80\":\"sample-neg\"},\"zones\":[\"zone-a\"]}"}}},
  "pods":{"items":[{
    "spec":{"readinessGates":[{"conditionType":"cloud.google.com/load-balancer-neg-ready"}]},
    "status":{"conditions":[{"type":"Ready","status":"True"},
      {"type":"cloud.google.com/load-balancer-neg-ready","status":"True","reason":"LoadBalancerNegReady","message":"Healthy in NEG sample-neg"}]}
  }]}
}
EOF
  run bash "$ENGINE/asserts/smoke-script.sh" "$scenario" "$idx"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ASSERTION_DEPTH: L1"* ]]
  # Non-default subnet: ingress-gce reflector.go:249-250 sets True without a NEG name.
  jq '.pods.items[0].status.conditions[1].message = "Pod belongs to a node in non-default subnet. Marking condition \"cloud.google.com/load-balancer-neg-ready\" to True."' \
    "$STATE" > "$STATE.subnet"
  run env STATE="$STATE.subnet" bash "$ENGINE/asserts/smoke-script.sh" "$scenario" "$idx"
  [ "$status" -eq 0 ]
  for mutation in '.gateway.status.conditions[0].status = "False"' '.gateway.status.addresses = []' \
    '.pods.items[0].status.conditions[1].message = "Pod belongs to a node in non-default subnet. Marking condition \"x\" to True." | .pods.items[0].status.conditions[1].status = "False"' \
    '.pods.items[0].status.conditions[1].message = "Pod belongs to a node in non-default subnet. Marking condition \"x\" to True." | .pods.items[0].status.conditions[1].reason = "LoadBalancerNegTimeout"' \
    '.pods.items[0].status.conditions[1].message = "Pod belongs to a node in non-default subnet. Marking condition \"x\" to True." | del(.pods.items[0].status.conditions[1])' \
    '.pods.items[0].status.conditions[1].message = "Waiting for pod to become healthy in at least one of the NEG(s): [sample-neg-x]"' \
    '.pods.items[0].status.conditions[1].message = "Pod is not in a node in non-default subnet."' \
    '.service.metadata.annotations = {}' '.service.metadata.annotations["cloud.google.com/neg-status"] = "invalid"' \
    '.service.metadata.annotations["cloud.google.com/neg-status"] |= (fromjson | .network_endpoint_groups = {"81":"sample-neg"} | tojson)' \
    '.pods.items = []' '.pods.items[0].spec.readinessGates = []' '.pods.items[0].status.conditions[0].status = "False"' \
    '.pods.items[0].status.conditions[1].reason = "LoadBalancerNegWithoutHealthCheck"' \
    '.pods.items[0].status.conditions[1].reason = "LoadBalancerNegTimeout"' \
    '.pods.items[0].status.conditions[1].message = "Pod does not belong to any NEG."' \
    '.pods.items[0].status.conditions[1].message = "Healthy in NEG sample-neg-old"' \
    '.pods.items += .pods.items | .pods.items[1].status.conditions[1].status = "False"'; do
    jq "$mutation" "$STATE" > "$STATE.bad"
    run env STATE="$STATE.bad" bash "$ENGINE/asserts/smoke-script.sh" "$scenario" "$idx"
    [ "$status" -ne 0 ]
  done
}
