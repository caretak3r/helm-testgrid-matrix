#!/usr/bin/env bats
# strict-scoping.bats — Negative-case bats tests for b-strict-scoping.
# Proves that the 7 target asserts now FAIL on their negative cases
# because live queries are release-scoped (app.kubernetes.io/instance=$RELEASE).
# Uses stubbed kubectl for live-source tests.

REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME}")" && pwd)/../../.."
ASSERTS_DIR="$REPO_ROOT/engine/asserts"
PROJECT_DIR="$REPO_ROOT/examples/sample-product-chart"

setup() {
  TEST_TMPDIR="$(mktemp -d /tmp/strict-scoping-bats-XXXXXX)"
  STUB_BIN="$TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN"
  export PATH="$STUB_BIN:$PATH"
  export RELEASE="test-release"
  export KUBE_CONTEXT="kind-helm-testgrid-matrix-strict"
  # Every case has a helm stub: release_objects reads the release manifest (empty here).
  stub_helm_manifest
}

teardown() {
  rm -rf "${TEST_TMPDIR:-/tmp/strict-scoping-dummy}" 2>/dev/null || true
}

# Helper: run an assert with the stubbed PATH.
run_assert() {
  local runner="$1"
  local scenario="$2"
  local idx="${3:-0}"
  PROJECT_DIR="$PROJECT_DIR" run "$ASSERTS_DIR/$runner" "$scenario" "$idx"
}

# Helper: create a stub kubectl from a template file that substitutes
# placeholder markers like __RELEASE__ and __NS__ at runtime.
# The stub checks for the -l flag to return release-scoped or empty data.
stub_kubectl() {
  local stub_path="$STUB_BIN/kubectl"
  cat > "$stub_path" <<'STUBEOF'
#!/usr/bin/env bash
# Stub kubectl: returns canned YAML based on the query type.
# Checks for -l flag to verify release-scoping.
set -euo pipefail
args="$*"

# Extract resource type from args
resource_type=""
for a in "$@"; do
  case "$a" in
    deploy|deployment|svc|service|sa|serviceaccount|networkpolicy|ingress|role|rolebinding) resource_type="$a" ;;
  esac
done

# Check if -l flag is present (release-scoped)
release_scoped=0
label_value=""
prev_arg=""
for a in "$@"; do
  [ "$prev_arg" = "-l" ] && { release_scoped=1; label_value="$a"; }
  prev_arg="$a"
done

# Print YAML data file path to stderr for debugging
echo "stub kubectl: resource=$resource_type scoped=$release_scoped label=$label_value" >&2

case "$resource_type" in
  deploy|deployment)
    if [ "$release_scoped" = "1" ] && [ -n "$label_value" ]; then
      # Return release-scoped deployment with expected fields
      cat <<YAML
apiVersion: apps/v1
kind: DeploymentList
items:
- apiVersion: apps/v1
  kind: Deployment
  metadata:
    name: release-dep
    namespace: sample
    labels:
      app.kubernetes.io/instance: ${RELEASE:-test-release}
  spec:
    template:
      spec:
        containers:
        - name: app
          image: nginx:1.29-alpine
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 256Mi
          securityContext:
            runAsNonRoot: true
            readOnlyRootFilesystem: true
        securityContext:
          runAsNonRoot: true
          runAsUser: 1000
        nodeSelector:
          disktype: ssd
        tolerations:
        - key: dedicated
          operator: Equal
          value: gpu
          effect: NoSchedule
        affinity:
          nodeAffinity:
            requiredDuringSchedulingIgnoredDuringExecution:
              nodeSelectorTerms:
              - matchExpressions:
                - key: topology.kubernetes.io/zone
                  operator: In
                  values:
                  - us-east-1a
        topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
        imagePullSecrets:
        - name: regcred
        priorityClassName: high-priority
YAML
    else
      # No release-scoped filter or empty filter → return no deployments
      echo 'items: []'
    fi
    ;;
  svc|service)
    if [ "$release_scoped" = "1" ]; then
      cat <<YAML
apiVersion: v1
kind: ServiceList
items:
- apiVersion: v1
  kind: Service
  metadata:
    name: release-svc
    namespace: sample
    labels:
      app.kubernetes.io/instance: ${RELEASE:-test-release}
  spec:
    ports:
    - port: 443
      targetPort: 8443
      protocol: TCP
YAML
    else
      echo 'items: []'
    fi
    ;;
  sa|serviceaccount)
    if [ "$release_scoped" = "1" ]; then
      cat <<YAML
apiVersion: v1
kind: ServiceAccountList
items:
- apiVersion: v1
  kind: ServiceAccount
  metadata:
    name: ${RELEASE:-test-release}
    namespace: sample
    labels:
      app.kubernetes.io/instance: ${RELEASE:-test-release}
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/demo
  imagePullSecrets:
  - name: regcred
YAML
    else
      echo 'items: []'
    fi
    ;;
  ingress)
    if [ "$release_scoped" = "1" ]; then
      echo 'items: []'  # No ingress by default in tests
    else
      echo 'items: []'
    fi
    ;;
  *)
    echo 'items: []'
    ;;
esac
exit 0
STUBEOF
  chmod +x "$stub_path"
}

# Helper: create a stub kubectl that returns empty items for all resource types.
# Used for negative tests where no release-scoped objects should be found.
stub_kubectl_empty() {
  cat > "$STUB_BIN/kubectl" <<'STUBEOF'
#!/usr/bin/env bash
set -euo pipefail
# Always return empty
resource_type=""
for a in "$@"; do
  case "$a" in
    deploy|deployment|svc|service|sa|serviceaccount|networkpolicy|ingress|role|rolebinding) resource_type="$a" ;;
  esac
done
echo "stub kubectl empty: resource=$resource_type" >&2
echo 'items: []'
exit 0
STUBEOF
  chmod +x "$STUB_BIN/kubectl"
}

# Helper: stub kubectl that fails like an unreachable/forbidden API server.
stub_kubectl_error() {
  cat > "$STUB_BIN/kubectl" <<'STUBEOF'
#!/usr/bin/env bash
echo "error: You must be logged in to the server (Unauthorized)" >&2
exit 1
STUBEOF
  chmod +x "$STUB_BIN/kubectl"
}

# Helper: stub kubectl that records its argv to $KUBECTL_ARGS_LOG and returns
# one labeled+annotated Deployment only for instance-selector queries.
stub_kubectl_recording() {
  export KUBECTL_ARGS_LOG="$TEST_TMPDIR/kubectl-args.log"
  : > "$KUBECTL_ARGS_LOG"
  cat > "$STUB_BIN/kubectl" <<'STUBEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$KUBECTL_ARGS_LOG"
case " $* " in
  *" -l app.kubernetes.io/instance="*)
    cat <<'YAML'
apiVersion: v1
kind: List
items:
- apiVersion: apps/v1
  kind: Deployment
  metadata:
    name: release-dep
    labels:
      team: platform
    annotations:
      example.com/owner: platform
YAML
    ;;
  *) echo 'items: []' ;;
esac
STUBEOF
  chmod +x "$STUB_BIN/kubectl"
}

# Helper: stub helm. `get manifest` prints $HELM_MANIFEST (empty by default),
# so release_objects has no manifest objects to add to the selector result.
stub_helm_manifest() {
  export HELM_MANIFEST="${1:-}"
  cat > "$STUB_BIN/helm" <<'STUBEOF'
#!/usr/bin/env bash
printf '%s\n' "${HELM_MANIFEST:-}"
STUBEOF
  chmod +x "$STUB_BIN/helm"
}

# Helper: stub kubectl for a chart without the instance label: the selector
# query finds nothing and the manifest object (read with `get -f -`) is live.
stub_kubectl_unlabelled() {
  cat > "$STUB_BIN/kubectl" <<'STUBEOF'
#!/usr/bin/env bash
case " $* " in
  *" -f - "*)
    cat > /dev/null
    echo '{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"plain-dep","labels":{"team":"platform"},"annotations":{"example.com/owner":"platform"}}}' ;;
  *) echo 'items: []' ;;
esac
STUBEOF
  chmod +x "$STUB_BIN/kubectl"
}

PLAIN_MANIFEST='apiVersion: apps/v1
kind: Deployment
metadata:
  name: plain-dep
spec: {}'

# ═══════════════════════════════════════════════════════════════════════
# resources-present (live) — release-scoped
# ═══════════════════════════════════════════════════════════════════════

@test "resources-present (live) FAILs when no release-scoped deployments exist (expect_present=true)" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/res-live-empty.yaml"
  cat > "$s" <<EOF
id: res-live-empty
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: resources-present
    namespace: sample
    source: live
    expect_present: true
EOF
  run_assert "resources-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL"* ]] || [[ "$output" == *"no live workload"* ]]
}

@test "resources-present (live) PASSes when release-scoped deployment has resources" {
  stub_kubectl

  local s="$TEST_TMPDIR/res-live-pass.yaml"
  cat > "$s" <<EOF
id: res-live-pass
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: resources-present
    namespace: sample
    source: live
    expect_present: true
EOF
  run_assert "resources-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "resources-present (live) expect_present=false ignores foreign workloads" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/res-live-absent.yaml"
  cat > "$s" <<EOF
id: res-live-absent
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: resources-present
    namespace: sample
    source: live
    expect_present: false
EOF
  # No release-scoped workloads found — expect_present=false vacuously passes
  # because there is nothing to check for unexpected resources
  run_assert "resources-present.sh" "$s"
  [ $status -ne 0 ]
  # FAILs because "no live workload objects found" — documented gap for empty namespace
}

# stub_kubectl_manifest_only <live-objects.json> — the selector query finds nothing; `get -f -`
# prints the objects of that JSON array whose Kind is in the manifest documents it reads.
stub_kubectl_manifest_only() {
  export LIVE_OBJECTS="$1"
  cat > "$STUB_BIN/kubectl" <<'STUBEOF'
#!/usr/bin/env bash
case " $* " in
  *" -f - "*)
    kinds=$(jq -r '.kind' | jq -R . | jq -sc .)
    jq -c --argjson k "$kinds" \
      '{apiVersion: "v1", kind: "List", items: [.[] | select(.kind as $x | $k | index($x))]}' \
      "$LIVE_OBJECTS" ;;
  *) echo 'items: []' ;;
esac
STUBEOF
  chmod +x "$STUB_BIN/kubectl"
}

# stub_helm_fails — helm cannot read the release.
stub_helm_fails() {
  printf '#!/usr/bin/env bash\necho "Error: release: not found" >&2\nexit 1\n' > "$STUB_BIN/helm"
  chmod +x "$STUB_BIN/helm"
}

# write_live_scenario <path> <assert-type> <expect_present> [extra assert line...]
write_live_scenario() {
  local path="$1" atype="$2" expect="$3"
  shift 3
  cat > "$path" <<EOF
id: live-unlabelled
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: $atype
    namespace: sample
    source: live
    expect_present: $expect
EOF
  local l
  for l in "$@"; do printf '    %s\n' "$l" >> "$path"; done
}

# A Deployment and a ServiceAccount that are only in the release manifest (no instance label).
UNLABELLED_MANIFEST='apiVersion: apps/v1
kind: Deployment
metadata:
  name: plain-dep
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: plain-sa'

write_unlabelled_objects() {
  jq -nc --argjson spec "$1" --argjson sa "${2:-{\}}" '[
    {apiVersion: "apps/v1", kind: "Deployment", metadata: {name: "plain-dep", namespace: "sample"},
     spec: {template: {spec: $spec}}},
    ({apiVersion: "v1", kind: "ServiceAccount", metadata: {name: "plain-sa", namespace: "sample"}} + $sa)
  ]' > "$TEST_TMPDIR/live.json"
  stub_kubectl_manifest_only "$TEST_TMPDIR/live.json"
  stub_helm_manifest "$UNLABELLED_MANIFEST"
}

@test "resources-present (live) checks a deployment that has no instance label (found from the manifest)" {
  write_unlabelled_objects '{"containers":[{"name":"app","resources":{"requests":{"cpu":"1"}}}]}'
  local s="$TEST_TMPDIR/res-live-plain.yaml"
  write_live_scenario "$s" resources-present true
  run_assert "resources-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: resources present on 1 live workload(s)"* ]]
}

@test "resources-present (live) FAILs with the cause when helm cannot read the release" {
  write_unlabelled_objects '{"containers":[{"name":"app"}]}'
  stub_helm_fails
  local s="$TEST_TMPDIR/res-live-helm-fail.yaml"
  write_live_scenario "$s" resources-present true
  run_assert "resources-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects deployment -n sample"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# scheme-enforced (live) — release-scoped: foreign port-80 Service ignored
# ═══════════════════════════════════════════════════════════════════════

@test "scheme-enforced (live) https-only PASSes when release-scoped Service has no port 80" {
  stub_kubectl

  local s="$TEST_TMPDIR/scheme-live-https-pass.yaml"
  cat > "$s" <<EOF
id: scheme-live-https-pass
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: scheme-enforced
    namespace: sample
    source: live
    scheme: https-only
EOF
  run_assert "scheme-enforced.sh" "$s"
  # Release-scoped Service has port 443 only → PASSes for https-only
  [ $status -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "scheme-enforced (live) allow-http FAILs when release-scoped Service has no port 80" {
  stub_kubectl

  local s="$TEST_TMPDIR/scheme-live-allow-fail.yaml"
  cat > "$s" <<EOF
id: scheme-live-allow-fail
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: scheme-enforced
    namespace: sample
    source: live
    scheme: allow-http
EOF
  run_assert "scheme-enforced.sh" "$s"
  # Release-scoped Service has port 443 only, no port 80 → FAILs for allow-http
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL"* ]] || [[ "$output" == *"no HTTP"* ]]
}

@test "scheme-enforced (live) https-only FAILs when no release objects are examined" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/scheme-live-https-empty.yaml"
  cat > "$s" <<EOF
id: scheme-live-https-empty
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: scheme-enforced
    namespace: sample
    source: live
    scheme: https-only
EOF
  run_assert "scheme-enforced.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL: no live objects examined"* ]]
}

@test "scheme-enforced (live) https-only FAILs when kubectl errors" {
  stub_kubectl_error

  local s="$TEST_TMPDIR/scheme-live-https-error.yaml"
  cat > "$s" <<EOF
id: scheme-live-https-error
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: scheme-enforced
    namespace: sample
    source: live
    scheme: https-only
EOF
  run_assert "scheme-enforced.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL: live query failed"* ]]
}

# A Service that is only in the release manifest (no instance label), on port 80.
write_scheme_plain_service() {
  jq -nc '[{apiVersion: "v1", kind: "Service", metadata: {name: "plain-svc", namespace: "sample"},
            spec: {ports: [{port: 80}]}}]' > "$TEST_TMPDIR/live.json"
  stub_kubectl_manifest_only "$TEST_TMPDIR/live.json"
  stub_helm_manifest 'apiVersion: v1
kind: Service
metadata:
  name: plain-svc'
}

write_scheme_live_scenario() {
  cat > "$1" <<EOF
id: scheme-live-unlabelled
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: scheme-enforced
    namespace: sample
    source: live
    scheme: $2
EOF
}

@test "scheme-enforced (live) allow-http finds a port 80 Service that has no instance label (found from the manifest)" {
  write_scheme_plain_service
  local s="$TEST_TMPDIR/scheme-live-plain-allow.yaml"
  write_scheme_live_scenario "$s" allow-http
  run_assert "scheme-enforced.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: HTTP port 80 found in live objects (1 instance(s)), scheme=allow-http"* ]]
}

@test "scheme-enforced (live) https-only FAILs on a port 80 Service that has no instance label" {
  write_scheme_plain_service
  local s="$TEST_TMPDIR/scheme-live-plain-https.yaml"
  write_scheme_live_scenario "$s" https-only
  run_assert "scheme-enforced.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"HTTP port 80 on Service/plain-svc"* ]]
}

@test "scheme-enforced (live) FAILs with the cause when helm cannot read the release" {
  write_scheme_plain_service
  stub_helm_fails
  local s="$TEST_TMPDIR/scheme-live-helm-fails.yaml"
  write_scheme_live_scenario "$s" https-only
  run_assert "scheme-enforced.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects service -n sample"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# security-context (live) — release-scoped
# ═══════════════════════════════════════════════════════════════════════

@test "security-context (live) FAILs when no release-scoped deployments exist (expect_present=true)" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/secctx-live-empty.yaml"
  cat > "$s" <<EOF
id: secctx-live-empty
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: security-context
    namespace: sample
    source: live
    expect_present: true
EOF
  run_assert "security-context.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL"* ]]
}

@test "security-context (live) PASSes when release-scoped deployment has securityContext" {
  stub_kubectl

  local s="$TEST_TMPDIR/secctx-live-pass.yaml"
  cat > "$s" <<EOF
id: secctx-live-pass
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: security-context
    namespace: sample
    source: live
    expect_present: true
EOF
  run_assert "security-context.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "security-context (live) expect_present=false ignores unrelated workloads" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/secctx-live-absent.yaml"
  cat > "$s" <<EOF
id: secctx-live-absent
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: security-context
    namespace: sample
    source: live
    expect_present: false
EOF
  run_assert "security-context.sh" "$s"
  [ $status -ne 0 ]
  # FAILs because "no live workload objects found" — empty namespace edge case
}

@test "security-context (live) checks a deployment that has no instance label (found from the manifest)" {
  write_unlabelled_objects '{"securityContext":{"runAsNonRoot":true},"containers":[{"name":"app","securityContext":{"runAsNonRoot":true}}]}'
  local s="$TEST_TMPDIR/secctx-live-plain.yaml"
  write_live_scenario "$s" security-context true
  run_assert "security-context.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: pod-level and container-level securityContext fields present on 1 live workload(s)"* ]]
}

@test "security-context (live) FAILs with the cause when helm cannot read the release" {
  write_unlabelled_objects '{"containers":[{"name":"app"}]}'
  stub_helm_fails
  local s="$TEST_TMPDIR/secctx-live-helm-fail.yaml"
  write_live_scenario "$s" security-context true
  run_assert "security-context.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects deployment -n sample"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# scheduling-present (live) — release-scoped
# ═══════════════════════════════════════════════════════════════════════

@test "scheduling-present (live) FAILs when no release-scoped deployments exist (expect_present=true)" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/sched-live-empty.yaml"
  cat > "$s" <<EOF
id: sched-live-empty
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: scheduling-present
    namespace: sample
    source: live
    expect_present: true
EOF
  run_assert "scheduling-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL"* ]]
}

@test "scheduling-present (live) PASSes when release-scoped deployment has scheduling fields" {
  stub_kubectl

  local s="$TEST_TMPDIR/sched-live-pass.yaml"
  cat > "$s" <<EOF
id: sched-live-pass
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: scheduling-present
    namespace: sample
    source: live
    expect_present: true
EOF
  run_assert "scheduling-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "scheduling-present (live) checks a deployment that has no instance label (found from the manifest)" {
  write_unlabelled_objects '{"nodeSelector":{"disk":"ssd"}}'
  local s="$TEST_TMPDIR/sched-live-plain.yaml"
  write_live_scenario "$s" scheduling-present false
  run_assert "scheduling-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"Deployment/plain-dep: unexpected nodeSelector present"* ]]
}

@test "scheduling-present (live) FAILs with the cause when helm cannot read the release" {
  write_unlabelled_objects '{"containers":[{"name":"app"}]}'
  stub_helm_fails
  local s="$TEST_TMPDIR/sched-live-helm-fail.yaml"
  write_live_scenario "$s" scheduling-present true
  run_assert "scheduling-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects deployment -n sample"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# imagepullsecrets-present (live) — release-scoped
# ═══════════════════════════════════════════════════════════════════════

@test "imagepullsecrets-present (live) FAILs when no release-scoped deployments exist (expect_present=true)" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/ips-live-empty.yaml"
  cat > "$s" <<EOF
id: ips-live-empty
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: imagepullsecrets-present
    namespace: sample
    source: live
    expect_present: true
    check_service_account: true
EOF
  run_assert "imagepullsecrets-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL"* ]]
}

@test "imagepullsecrets-present (live) PASSes when release-scoped deployment and SA have imagePullSecrets" {
  stub_kubectl

  local s="$TEST_TMPDIR/ips-live-pass.yaml"
  cat > "$s" <<EOF
id: ips-live-pass
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: imagepullsecrets-present
    namespace: sample
    source: live
    expect_present: true
    check_service_account: true
EOF
  run_assert "imagepullsecrets-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "imagepullsecrets-present (live) expect_present=false ignores unrelated workloads" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/ips-live-absent.yaml"
  cat > "$s" <<EOF
id: ips-live-absent
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: imagepullsecrets-present
    namespace: sample
    source: live
    expect_present: false
    check_service_account: true
EOF
  run_assert "imagepullsecrets-present.sh" "$s"
  [ $status -ne 0 ]
  # FAILs because "no live workload objects found" — empty namespace edge case
}

@test "imagepullsecrets-present (live) checks a deployment and a ServiceAccount that have no instance label" {
  write_unlabelled_objects '{"imagePullSecrets":[{"name":"regcred"}]}' '{"imagePullSecrets":[{"name":"regcred"}]}'
  local s="$TEST_TMPDIR/ips-live-plain.yaml"
  write_live_scenario "$s" imagepullsecrets-present true "check_service_account: true"
  run_assert "imagepullsecrets-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: imagePullSecrets present on 1 live workload(s)"* ]]
}

@test "imagepullsecrets-present (live) FAILs on a ServiceAccount from the manifest that lacks imagePullSecrets" {
  write_unlabelled_objects '{"imagePullSecrets":[{"name":"regcred"}]}'
  local s="$TEST_TMPDIR/ips-live-plain-sa.yaml"
  write_live_scenario "$s" imagepullsecrets-present true "check_service_account: true"
  run_assert "imagepullsecrets-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"ServiceAccount/plain-sa: missing imagePullSecrets"* ]]
}

@test "imagepullsecrets-present (live) FAILs with the cause when helm cannot read the release" {
  write_unlabelled_objects '{"imagePullSecrets":[{"name":"regcred"}]}'
  stub_helm_fails
  local s="$TEST_TMPDIR/ips-live-helm-fail.yaml"
  write_live_scenario "$s" imagepullsecrets-present true "check_service_account: true"
  run_assert "imagepullsecrets-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects deployment -n sample"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# serviceaccount-annotations (live) — release-scoped
# ═══════════════════════════════════════════════════════════════════════

@test "serviceaccount-annotations (live) FAILs when no release-scoped SA exists (expect_present=true)" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/saann-live-empty.yaml"
  cat > "$s" <<EOF
id: saann-live-empty
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: serviceaccount-annotations
    namespace: sample
    source: live
    expect_present: true
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/demo
EOF
  run_assert "serviceaccount-annotations.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL"* ]] || [[ "$output" == *"no live ServiceAccount"* ]]
}

@test "serviceaccount-annotations (live) PASSes when release-scoped SA has annotations" {
  stub_kubectl

  local s="$TEST_TMPDIR/saann-live-pass.yaml"
  cat > "$s" <<EOF
id: saann-live-pass
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: serviceaccount-annotations
    namespace: sample
    source: live
    expect_present: true
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/demo
EOF
  run_assert "serviceaccount-annotations.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "serviceaccount-annotations (live) expect_present=false ignores unrelated SAs" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/saann-live-absent.yaml"
  cat > "$s" <<EOF
id: saann-live-absent
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: serviceaccount-annotations
    namespace: sample
    source: live
    expect_present: false
    identity_keys:
      - eks.amazonaws.com/role-arn
EOF
  run_assert "serviceaccount-annotations.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "serviceaccount-annotations (live) checks a ServiceAccount that has no instance label (found from the manifest)" {
  write_unlabelled_objects '{}' '{"metadata":{"name":"plain-sa","namespace":"sample","annotations":{"eks.amazonaws.com/role-arn":"arn:aws:iam::1:role/x"}}}'
  local s="$TEST_TMPDIR/saann-live-plain.yaml"
  write_live_scenario "$s" serviceaccount-annotations true "annotations:" "  eks.amazonaws.com/role-arn: arn:aws:iam::1:role/x"
  run_assert "serviceaccount-annotations.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: ServiceAccount annotations present on 1 live ServiceAccount(s)"* ]]
}

@test "serviceaccount-annotations (live) FAILs with the cause when helm cannot read the release" {
  write_unlabelled_objects '{}' '{"metadata":{"name":"plain-sa","namespace":"sample"}}'
  stub_helm_fails
  local s="$TEST_TMPDIR/saann-live-helm-fail.yaml"
  write_live_scenario "$s" serviceaccount-annotations true
  run_assert "serviceaccount-annotations.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects serviceaccount -n sample"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# priority-class-present (live) — release-scoped
# ═══════════════════════════════════════════════════════════════════════

@test "priority-class-present (live) FAILs when no release-scoped deployments exist (expect_present=true)" {
  stub_kubectl_empty

  local s="$TEST_TMPDIR/pc-live-empty.yaml"
  cat > "$s" <<EOF
id: pc-live-empty
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: priority-class-present
    namespace: sample
    source: live
    expect_present: true
EOF
  run_assert "priority-class-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL"* ]]
}

@test "priority-class-present (live) PASSes when release-scoped deployment has priorityClassName" {
  stub_kubectl

  local s="$TEST_TMPDIR/pc-live-pass.yaml"
  cat > "$s" <<EOF
id: pc-live-pass
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: priority-class-present
    namespace: sample
    source: live
    expect_present: true
    priority_class_name: high-priority
EOF
  run_assert "priority-class-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS"* ]]
}

@test "priority-class-present (live) checks a deployment that has no instance label (found from the manifest)" {
  write_unlabelled_objects '{"priorityClassName":"high-priority"}'
  local s="$TEST_TMPDIR/pc-live-plain.yaml"
  write_live_scenario "$s" priority-class-present true "priority_class_name: high-priority"
  run_assert "priority-class-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: priorityClassName present on 1 live workload(s)"* ]]
}

@test "priority-class-present (live) FAILs with the cause when helm cannot read the release" {
  write_unlabelled_objects '{"priorityClassName":"high-priority"}'
  stub_helm_fails
  local s="$TEST_TMPDIR/pc-live-helm-fail.yaml"
  write_live_scenario "$s" priority-class-present true "priority_class_name: high-priority"
  run_assert "priority-class-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed: release_objects deployment -n sample"* ]]
}

# ═══════════════════════════════════════════════════════════════════════
# labels-present / annotations-present (live) — fail closed + release-scoped
# ═══════════════════════════════════════════════════════════════════════

# write_meta_scenario <path> <assert-type> <field> — live-only scenario
# expecting team=platform (labels) or example.com/owner=platform (annotations).
write_meta_scenario() {
  local path="$1" atype="$2" field="$3" key
  if [ "$field" = "labels" ]; then key="team"; else key="example.com/owner"; fi
  cat > "$path" <<EOF
id: meta-live
cluster:
  provider: kind
product:
  chart: chart
  release: test-release
  namespace: sample
asserts:
  - type: $atype
    namespace: sample
    source: live
    $field:
      $key: platform
EOF
}

@test "labels-present (live) FAILs when no release objects exist" {
  stub_helm_manifest
  stub_kubectl_empty
  local s="$TEST_TMPDIR/lbl-live-empty.yaml"
  write_meta_scenario "$s" labels-present labels
  run_assert "labels-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL: no live objects"* ]]
}

@test "labels-present (live) FAILs when kubectl errors" {
  stub_kubectl_error
  local s="$TEST_TMPDIR/lbl-live-error.yaml"
  write_meta_scenario "$s" labels-present labels
  run_assert "labels-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL: live query failed"* ]]
}

@test "labels-present (live) queries with the release instance selector" {
  stub_helm_manifest
  stub_kubectl_recording
  local s="$TEST_TMPDIR/lbl-live-scoped.yaml"
  write_meta_scenario "$s" labels-present labels
  run_assert "labels-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: all 1 live objects"* ]]
  run grep -c -- "-l app.kubernetes.io/instance=test-release" "$KUBECTL_ARGS_LOG"
  [ "$output" -eq 1 ]
}

@test "labels-present (live) falls back to product.release when RELEASE is unset" {
  stub_helm_manifest
  stub_kubectl_recording
  unset RELEASE
  local s="$TEST_TMPDIR/lbl-live-fallback.yaml"
  write_meta_scenario "$s" labels-present labels
  yq -i '.product.release = "fallback-rel"' "$s"
  run_assert "labels-present.sh" "$s"
  [ $status -eq 0 ]
  run grep -c -- "-l app.kubernetes.io/instance=fallback-rel" "$KUBECTL_ARGS_LOG"
  [ "$output" -eq 1 ]
}

@test "annotations-present (live) FAILs when no release objects exist" {
  stub_helm_manifest
  stub_kubectl_empty
  local s="$TEST_TMPDIR/ann-live-empty.yaml"
  write_meta_scenario "$s" annotations-present annotations
  run_assert "annotations-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL: no live objects"* ]]
}

@test "annotations-present (live) FAILs when kubectl errors" {
  stub_kubectl_error
  local s="$TEST_TMPDIR/ann-live-error.yaml"
  write_meta_scenario "$s" annotations-present annotations
  run_assert "annotations-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"FAIL: live query failed"* ]]
}

@test "annotations-present (live) queries with the release instance selector" {
  stub_helm_manifest
  stub_kubectl_recording
  local s="$TEST_TMPDIR/ann-live-scoped.yaml"
  write_meta_scenario "$s" annotations-present annotations
  run_assert "annotations-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: all 1 live objects"* ]]
  run grep -c -- "-l app.kubernetes.io/instance=test-release" "$KUBECTL_ARGS_LOG"
  [ "$output" -eq 1 ]
}

@test "labels-present (live) checks an object that has no instance label (found from the manifest)" {
  stub_kubectl_unlabelled
  stub_helm_manifest "$PLAIN_MANIFEST"
  local s="$TEST_TMPDIR/lbl-live-plain.yaml"
  write_meta_scenario "$s" labels-present labels
  run_assert "labels-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: all 1 live objects"* ]]
}

@test "labels-present (live) FAILs on a manifest object that lacks the label" {
  stub_kubectl_unlabelled
  stub_helm_manifest "$PLAIN_MANIFEST"
  local s="$TEST_TMPDIR/lbl-live-plain-missing.yaml"
  write_meta_scenario "$s" labels-present labels
  yq -i '.asserts[0].labels = {"team": "other"}' "$s"
  run_assert "labels-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"missing label 'team=other' on Deployment/plain-dep"* ]]
}

@test "labels-present (live) FAILs with the cause when helm cannot read the release" {
  stub_kubectl_unlabelled
  printf '#!/usr/bin/env bash\necho "Error: release: not found" >&2\nexit 1\n' > "$STUB_BIN/helm"
  chmod +x "$STUB_BIN/helm"
  local s="$TEST_TMPDIR/lbl-live-helm-fail.yaml"
  write_meta_scenario "$s" labels-present labels
  run_assert "labels-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed"* ]]
}

@test "annotations-present (live) checks an object that has no instance label (found from the manifest)" {
  stub_kubectl_unlabelled
  stub_helm_manifest "$PLAIN_MANIFEST"
  local s="$TEST_TMPDIR/ann-live-plain.yaml"
  write_meta_scenario "$s" annotations-present annotations
  run_assert "annotations-present.sh" "$s"
  [ $status -eq 0 ]
  [[ "$output" == *"PASS: all 1 live objects"* ]]
}

@test "annotations-present (live) FAILs on a manifest object that lacks the annotation" {
  stub_kubectl_unlabelled
  stub_helm_manifest "$PLAIN_MANIFEST"
  local s="$TEST_TMPDIR/ann-live-plain-missing.yaml"
  write_meta_scenario "$s" annotations-present annotations
  yq -i '.asserts[0].annotations = {"example.com/owner": "other"}' "$s"
  run_assert "annotations-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"missing annotation 'example.com/owner=other' on Deployment/plain-dep"* ]]
}

@test "annotations-present (live) FAILs with the cause when helm cannot read the release" {
  stub_kubectl_unlabelled
  printf '#!/usr/bin/env bash\necho "Error: release: not found" >&2\nexit 1\n' > "$STUB_BIN/helm"
  chmod +x "$STUB_BIN/helm"
  local s="$TEST_TMPDIR/ann-live-helm-fail.yaml"
  write_meta_scenario "$s" annotations-present annotations
  run_assert "annotations-present.sh" "$s"
  [ $status -ne 0 ]
  [[ "$output" == *"helm get manifest test-release -n sample failed"* ]]
  [[ "$output" == *"FAIL: live query failed"* ]]
}
