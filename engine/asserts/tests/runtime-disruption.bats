#!/usr/bin/env bats
# Run the example scenarios with Helm, then substitute malformed renders.
setup() {
  ENGINE="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  PROJECT_DIR="$ENGINE/../examples/sample-product-chart"
  [ -d "$PROJECT_DIR" ] || PROJECT_DIR="$ENGINE/../../../../examples/sample-product-chart"
  export PROJECT_DIR
  local scenarios="$PROJECT_DIR/chart-test/scenarios/capability"
  export D="$BATS_TEST_TMPDIR"
  RUNTIME="$D/runtime.yaml"
  ANNOTATIONS="$D/annotations.yaml"
  cp -f "$scenarios/scheduling-runtime-class.yaml" "$RUNTIME"
  cp -f "$scenarios/scheduling-disruption-annotations.yaml" "$ANNOTATIONS"
  export PATH="$D:$PATH"
  cat > "$D/kubectl" <<'SH'
#!/usr/bin/env bash
touch "$D/live"
exit 1
SH
  chmod +x "$D/kubectl"
}

teardown() {
  [ ! -e "$D/live" ]
}

stub_render() {
  cat > "$D/render.yaml"
  cat > "$D/helm" <<'SH'
#!/usr/bin/env bash
[ "$1" = template ] || exit 1
cat "$D/render.yaml"
SH
  chmod +x "$D/helm"
}

@test "RuntimeClass and disruption scenarios pass the schema and reject invalid field types" {
  command -v check-jsonschema >/dev/null || skip "check-jsonschema unavailable"
  local schema="$ENGINE/templates/scenario.schema.json" edit
  check-jsonschema --schemafile "$schema" "$RUNTIME" "$ANNOTATIONS"
  for edit in 'runtimeClassName = false' 'runtimeClassName = ""' 'check_runtimeClassName = "yes"'; do
    yq ".asserts[0].$edit" "$RUNTIME" > "$D/bad.yaml"
    run check-jsonschema --schemafile "$schema" "$D/bad.yaml"
    [ "$status" -eq 1 ]
  done
}

@test "RuntimeClass renders gVisor and Kata across all three sample Deployments" {
  [ "$(yq '.product.set.runtimeClassName' "$RUNTIME")" = gvisor ]
  [ "$(yq '.asserts[0].runtimeClassName' "$RUNTIME")" = gvisor ]
  local runtime
  for runtime in gvisor kata; do
    yq -i ".product.set.runtimeClassName = \"$runtime\" | .asserts[0].runtimeClassName = \"$runtime\"" "$RUNTIME"
    run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
    [ "$status" -eq 0 ]
    [[ "$output" == *"3 workload(s) (runtimeClassName)"* ]]
  done
}

@test "an expected runtime opts in, an explicit false preserves the existing scheduling checks" {
  yq -i 'del(.asserts[0].check_runtimeClassName) | .asserts[0].runtimeClassName = "kata" |
         .asserts[0].check_nodeSelector = true | .product.set."nodeSelector.pool" = "worker"' "$RUNTIME"
  run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"runtimeClassName expected='kata'"* ]]
  yq -i '.asserts[0].check_runtimeClassName = false' "$RUNTIME"
  run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"(nodeSelector)"* ]]
}

@test "RuntimeClass rejects a wrong, missing, empty or non-string value on a later workload" {
  local spec
  for spec in '{runtimeClassName: kata}' '{}' '{runtimeClassName: ""}' '{runtimeClassName: true}'; do
    stub_render <<YAML
kind: Deployment
metadata: {name: good}
spec: {template: {spec: {runtimeClassName: gvisor}}}
---
kind: StatefulSet
metadata: {name: bad}
spec: {template: {spec: $spec}}
YAML
    run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
    [ "$status" -ne 0 ]
    [[ "$output" == *"StatefulSet/bad"*"runtimeClassName"* ]]
  done
}

@test "RuntimeClass absence rejects a leaked class but the default chart omits it" {
  yq -i '.asserts[0].expect_present = false | del(.asserts[0].runtimeClassName)' "$RUNTIME"
  run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"unexpected runtimeClassName"* ]]
  yq -i 'del(.product.set.runtimeClassName)' "$RUNTIME"
  run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"3 workload(s)"* ]]
}

@test "RuntimeClass checks direct Pods and nested CronJob templates in a mixed chart" {
  stub_render <<'YAML'
kind: Deployment
metadata: {name: first}
spec: {template: {spec: {runtimeClassName: gvisor}}}
---
kind: Pod
metadata: {name: worker}
spec: {runtimeClassName: kata}
---
kind: CronJob
metadata: {name: timer}
spec: {jobTemplate: {spec: {template: {spec: {}}}}}
YAML
  run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"Pod/worker"* && "$output" == *"CronJob/timer"* ]]
  yq -i '(select(.kind == "Pod") | .spec.runtimeClassName) = "gvisor" |
         (select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.runtimeClassName) = "gvisor"' "$D/render.yaml"
  run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"3 workload(s)"* ]]
}

@test "the same RuntimeClass expectation applies to a stubbed release Deployment" {
  yq -i '.asserts[0].source = "live"' "$RUNTIME"
  export KUBE_CONTEXT=kind-stub RELEASE=sample
  cat > "$D/helm" <<'SH'
#!/usr/bin/env bash
[[ "$*" == "--kube-context kind-stub get manifest sample -n sample" ]]
SH
  cat > "$D/kubectl" <<'SH'
#!/usr/bin/env bash
[[ "$*" == "--context kind-stub get deployment -n sample -l app.kubernetes.io/instance=sample -o json" ]] || exit 1
echo "{kind: Deployment, metadata: {name: app}, spec: {template: {spec: {runtimeClassName: $CLASS}}}}"
SH
  chmod +x "$D/helm" "$D/kubectl"
  CLASS=kata run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"Deployment/app: runtimeClassName expected='gvisor'"* ]]
  CLASS=gvisor run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS:"* ]]
}

@test "disruption annotations render on all sample pod templates" {
  run "$ENGINE/asserts/annotations-present.sh" "$ANNOTATIONS" 0
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS:"*"6 pod disruption checks"* ]]
}

@test "an empty YAML document cannot hide a later workload from either rendered assertion" {
  stub_render <<'YAML'
kind: Deployment
metadata: {name: good}
spec:
  template:
    spec: {runtimeClassName: gvisor}
    metadata:
      annotations:
        cluster-autoscaler.kubernetes.io/safe-to-evict: "false"
        karpenter.sh/do-not-disrupt: "true"
---
# empty
---
kind: Deployment
metadata: {name: last}
spec: {template: {spec: {}}}
YAML
  run "$ENGINE/asserts/scheduling-present.sh" "$RUNTIME" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"Deployment/last"*"runtimeClassName"* ]]
  run "$ENGINE/asserts/annotations-present.sh" "$ANNOTATIONS" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"Deployment/last"*"safe-to-evict"* && "$output" == *"do-not-disrupt"* ]]
}

@test "a Service with matching disruption annotations cannot satisfy a pod check" {
  yq -i 'del(.asserts[0].kinds)' "$ANNOTATIONS"
  stub_render <<'YAML'
kind: Service
metadata:
  name: svc
  annotations:
    cluster-autoscaler.kubernetes.io/safe-to-evict: "false"
    karpenter.sh/do-not-disrupt: "true"
YAML
  run "$ENGINE/asserts/annotations-present.sh" "$ANNOTATIONS" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"no rendered pods"* ]]
}

@test "disruption checks accept direct Pod and CronJob pod metadata and ignore unrelated Services" {
  yq -i 'del(.asserts[0].kinds)' "$ANNOTATIONS"
  stub_render <<'YAML'
kind: Service
metadata: {name: svc}
---
kind: Pod
metadata:
  name: worker
  annotations:
    cluster-autoscaler.kubernetes.io/safe-to-evict: "false"
    karpenter.sh/do-not-disrupt: "true"
---
kind: CronJob
metadata: {name: timer}
spec:
  jobTemplate:
    spec:
      template:
        metadata:
          annotations:
            cluster-autoscaler.kubernetes.io/safe-to-evict: "false"
            karpenter.sh/do-not-disrupt: "true"
YAML
  run "$ENGINE/asserts/annotations-present.sh" "$ANNOTATIONS" 0
  [ "$status" -eq 0 ]
  yq -i 'del(.spec.jobTemplate.spec.template.metadata.annotations)' "$D/render.yaml"
  run "$ENGINE/asserts/annotations-present.sh" "$ANNOTATIONS" 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"CronJob/timer"* ]]
}

@test "disruption annotations on controller metadata cannot hide a missing or wrong pod value" {
  local key value
  stub_render <<'YAML'
kind: Deployment
metadata:
  name: good
spec:
  template:
    metadata:
      annotations:
        cluster-autoscaler.kubernetes.io/safe-to-evict: "false"
        karpenter.sh/do-not-disrupt: "true"
---
kind: Deployment
metadata:
  name: bad
  annotations: &expected
    cluster-autoscaler.kubernetes.io/safe-to-evict: "false"
    karpenter.sh/do-not-disrupt: "true"
spec: {template: {metadata: {annotations: *expected}}}
YAML
  cp -f "$D/render.yaml" "$D/valid.yaml"
  for key in cluster-autoscaler.kubernetes.io/safe-to-evict karpenter.sh/do-not-disrupt; do
    for value in null '"wrong"' true; do
      yq "select(di == 0), (select(di == 1) | explode(.) | .spec.template.metadata.annotations[\"$key\"] = $value)" \
        "$D/valid.yaml" > "$D/render.yaml"
      run "$ENGINE/asserts/annotations-present.sh" "$ANNOTATIONS" 0
      [ "$status" -ne 0 ]
      [[ "$output" == *"Deployment/bad"* && "$output" == *"$key"* ]]
      [[ "$output" != *"Deployment/good"* ]]
    done
  done
}
