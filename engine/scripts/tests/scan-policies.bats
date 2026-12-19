#!/usr/bin/env bats
# Exercise the shell entry point and real CLI. No policy binaries or cluster.

setup() {
  SCAN="$BATS_TEST_DIRNAME/../scan-policies.sh"
  export PROJECT_DIR="$BATS_TEST_TMPDIR/project with spaces"
  export LOG="$BATS_TEST_TMPDIR/calls"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  unset REPORTS_DIR DASHBOARD_OUT KYVERNO GATOR RENDER_RC
  REPORTS="$PROJECT_DIR/chart-test/reports"
  mkdir -p "$PROJECT_DIR/charts/web" "$BATS_TEST_TMPDIR/bin"
  echo 'name: web' > "$PROJECT_DIR/charts/web/Chart.yaml"
  printf 'schema_version: 2\nchart_dir: charts/web\n' > "$PROJECT_DIR/helm-testgrid-matrix.yaml"
  cat > "$BATS_TEST_TMPDIR/bin/helm" <<'EOF'
#!/usr/bin/env bash
echo "helm $*" >> "$LOG"
[[ $1 == template && $3 -ef "$PROJECT_DIR/charts/web" ]] || exit 8
echo 'kind: Pod
apiVersion: v1
metadata: {name: web}'
exit "${RENDER_RC:-0}"
EOF
  cat > "$BATS_TEST_TMPDIR/bin/kyverno" <<'EOF'
#!/usr/bin/env bash
echo "kyverno $*" >> "$LOG"
[[ $1 == apply && -f $2 && -d $3 && $4 == --resource && $6 == --policy-report ]] || exit 8
grep -q 'name: web' "$5" || exit 9
echo "$5" > "$LOG.render"
case "${KYVERNO:-pass}" in
  pass) echo 'kind: ClusterPolicyReport
results: [{result: pass, policy: pss-baseline, rule: enforce-baseline}]' ;;
  fail) echo 'kind: ClusterPolicyReport
results:
  - result: fail
    policy: require-probes
    rule: check-probes
    message: Missing probe
    resources: [{kind: Pod, name: web, namespace: shop}]'
    exit 1 ;;
  broken) echo 'kind: ClusterPolicyReport
results: [{result: error, policy: require-probes, rule: probes}]' ;;
  skipped) echo 'kind: ClusterPolicyReport
results: [{result: skip, policy: require-probes, rule: probes}]' ;;
  incomplete) echo 'kind: ClusterPolicyReport
results: [{result: pass}]' ;;
  empty) exit 0 ;;
esac
EOF
  cat > "$BATS_TEST_TMPDIR/bin/gator" <<'EOF'
#!/usr/bin/env bash
echo "gator $*" >> "$LOG"
[[ $1 == test && -d $3 && -f $5 && -f $7 && $9 == "$(cat "$LOG.render")" ]] || exit 8
[[ ${10} == --output=json ]] && grep -q 'name: web' "$9" || exit 9
case "${GATOR:-pass}" in
  pass) echo null ;;
  fail) echo '[{"constraint":{"metadata":{"name":"baseline-no-privileged"}},"msg":"Privileged container","violatingObject":{"kind":"Pod","metadata":{"name":"web","namespace":"shop"},"spec":{"private":"NEVER_PUBLISH"}}}]'
    exit 1 ;;
  broken) echo '[]'; exit 1 ;;
  malformed) echo 'not json' ;;
esac
EOF
  for cmd in kind kubectl docker conftest; do
    cat > "$BATS_TEST_TMPDIR/bin/$cmd" <<'EOF'
#!/usr/bin/env bash
echo forbidden >> "$LOG"
exit 99
EOF
  done
  chmod +x "$BATS_TEST_TMPDIR/bin/"*
}

@test "scan-policies: render once with ordered values and both restricted packs" {
  cd "$PROJECT_DIR"
  touch 'first values.yaml' last.yaml
  run bash "$SCAN" --profile restricted --namespace shop -f 'first values.yaml' -f last.yaml
  [ "$status" -eq 0 ]
  jq -e '.violations == [] and .profile == "restricted"' <<<"$output"
  [ "$(wc -l < "$LOG")" -eq 3 ]
  grep -E '^helm template .*shop .*first values.yaml .*last.yaml' "$LOG"
  grep -E '^kyverno apply .*/kyverno/pss-restricted.yaml .*/kyverno/best-practices ' "$LOG"
  grep -E '^gator test -f .*/gatekeeper/templates -f .*/gatekeeper/pss-restricted.yaml -f .*/gatekeeper/best-practices.yaml ' "$LOG"
  [ ! -e "$(cat "$LOG.render")" ]
}

@test "scan-policies: both deny engines contribute to the gate and dashboard" {
  export KYVERNO=fail GATOR=fail
  run bash "$SCAN"
  [ "$status" -eq 1 ]
  jq -e '.violations | length == 2 and (map(.engine) | sort == ["gator","kyverno"]) and
    all(.[]; .kind == "Pod" and .namespace == "shop" and .name == "web")' <<<"$output"
  [ "$(grep -c 'pss-baseline.yaml' "$LOG")" -eq 2 ]
  jq -e '.recommendations | length == 2 and all(.[];
    .category == "policy-violation" and .status == "open" and .chart_path == "charts/web"
    and .affected_objects == ["Pod"] and .run_refs == [])' "$REPORTS/recommendations.json"
  grep -F 'require-probes' "$REPORTS/dist/recommendations.html"
  grep -F 'baseline-no-privileged' "$REPORTS/dist/recommendations.html"
  [[ "$output" != *NEVER_PUBLISH* ]]
  run grep -r NEVER_PUBLISH "$REPORTS"
  [ "$status" -eq 1 ]
  [ ! -e "$(cat "$LOG.render")" ]
}

@test "scan-policies: a Gator denial alone blocks the next command" {
  export GATOR=fail
  run bash "$SCAN" --reports-dir "$BATS_TEST_TMPDIR/custom"
  [ "$status" -eq 1 ]
  jq -e '.violations | length == 1 and .[0].policy == "baseline-no-privileged"' <<<"$output"
  [ -f "$BATS_TEST_TMPDIR/custom/recommendations.json" ]
  [ ! -e "$REPORTS" ]
}

@test "scan-policies: partial Helm output never reaches the policy tools" {
  export RENDER_RC=1
  run bash "$SCAN"
  [ "$status" -eq 2 ]
  [[ "$output" == *helm* ]]
  [ "$(wc -l < "$LOG")" -eq 1 ]
  [ ! -e "$REPORTS" ]
}

@test "scan-policies: invalid profile rejected before rendering" {
  run bash "$SCAN" --profile ../admission
  [ "$status" -eq 2 ]
  [[ "$output" == *profile* ]]
  [ ! -e "$LOG" ]
}

@test "scan-policies: incomplete scans cannot clear or partially replace prior findings" {
  export KYVERNO=fail
  run bash "$SCAN"
  [ "$status" -eq 1 ]
  cp -f "$REPORTS/recommendations.json" "$BATS_TEST_TMPDIR/before"
  for mode in KYVERNO=broken KYVERNO=empty KYVERNO=skipped KYVERNO=incomplete GATOR=broken GATOR=malformed; do
    run env "$mode" bash "$SCAN"
    [ "$status" -eq 2 ]
    cmp "$BATS_TEST_TMPDIR/before" "$REPORTS/recommendations.json"
    [ ! -e "$(cat "$LOG.render")" ]
  done
}
