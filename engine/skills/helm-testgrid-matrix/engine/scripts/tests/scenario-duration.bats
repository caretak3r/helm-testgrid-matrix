#!/usr/bin/env bats

setup() {
  engine="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  . "$engine/scripts/lib/result-emit.sh"
  result="$BATS_TEST_TMPDIR/result.yaml"
}

_start_at() {
  now="$1"
  date() { echo "$now"; }
  result_init "$result" probe scenario project kind
}

@test "completed scenarios record numeric elapsed seconds across midnight" {
  local verdict
  for verdict in PASS FAIL SKIP; do
    _start_at 2026-12-19T23:59:56Z
    yq -e 'has("duration_s") == false' "$result"
    now=2026-12-20T00:00:12Z
    result_finalize "$result" "$verdict" logs
    yq -o=json "$result" | jq -e --arg verdict "$verdict" '
      .status == $verdict and .duration_s == 16 and
      .started_at == "2026-12-19T23:59:56Z" and .finished_at == "2026-12-20T00:00:12Z"'
  done
}

@test "failed and interrupted scenarios retain diagnostics and elapsed time" {
  _start_at 2026-12-19T12:00:00Z
  now=2026-12-19T12:00:03Z
  result_mark_failed "$result" cluster-up "failed to start"
  yq -o=json "$result" | jq -e '.status == "FAIL" and .fail_stage == "cluster-up" and .duration_s == 3'
  result_init "$result" probe scenario project kind
  now=2026-12-19T12:00:10Z
  result_mark_interrupted "$result"
  yq -o=json "$result" | jq -e '.status == "INTERRUPTED" and .fail_stage == "signal" and .duration_s == 7'
}

@test "a backward clock adjustment yields zero seconds" {
  _start_at 2026-12-19T12:00:01Z
  now=2026-12-19T12:00:00Z
  result_finalize "$result" PASS logs
  yq -o=json "$result" | jq -e '.duration_s == 0'
}

@test "result schema accepts legacy results and fractional seconds but rejects negative or quoted times" {
  if ! command -v check-jsonschema >/dev/null 2>&1; then
    skip "check-jsonschema not installed"
  fi
  local schema="$engine/templates/result.schema.json"
  result_init "$result" probe scenario project kind
  result_finalize "$result" PASS logs
  yq -i 'del(.duration_s)' "$result"
  check-jsonschema --schemafile "$schema" "$result"
  yq -i '.duration_s = 1.5' "$result"
  check-jsonschema --schemafile "$schema" "$result"
  yq -i '.duration_s = -1' "$result"
  run check-jsonschema --schemafile "$schema" "$result"
  [ "$status" -ne 0 ]
  yq -i '.duration_s = "1.5"' "$result"
  run check-jsonschema --schemafile "$schema" "$result"
  [ "$status" -ne 0 ]
}

@test "benchmark stores the same full invocation time in CSV and completed evidence only" {
  local root="$BATS_TEST_TMPDIR" tool id seconds
  mkdir -p "$root/scripts" "$root/scenarios" "$root/bin"
  ln -s "$engine/scripts/lib" "$root/scripts/lib"
  # Replace only the absolute resource timer in a disposable script copy.
  sed 's|/usr/bin/time|bench-time|g' "$engine/scripts/benchmark-scenarios.sh" > "$root/scripts/bench.sh"
  cat > "$root/bin/bench-time" <<'EOF'
#!/bin/sh
shift
if [ "$1" = -o ]; then shift 2; fi
exec "$@"
EOF
  for tool in kind kubectl docker helm; do
    printf '#!/bin/sh\nexit 0\n' > "$root/bin/$tool"
  done
  chmod +x "$root/bin/"*
  echo 'exit 0' > "$root/scripts/cluster-down.sh"
  cat > "$root/scripts/run-scenario.sh" <<'EOF'
id=$(yq '.id' "$1")
dir="$REPORTS_DIR/scenario-$id"
mkdir -p "$dir"
echo "==> Report dir: $dir"
echo "scenario_id: $id" > "$dir/result.yaml"
case "$id" in
  pass) echo 'status: PASS' ;;
  fail) printf 'status: FAIL\nfail_stage: cluster-up\nduration_s: 99999\n'; exit 1 ;;
  authored) echo 'status: AUTHORED' ;;
  incomplete) exit 1 ;;
  corrupt) printf 'status: PASS\nasserts: [broken\n' ;;
esac >> "$dir/result.yaml"
EOF
  for id in pass fail authored incomplete corrupt; do
    echo "id: $id" > "$root/scenarios/$id.yaml"
  done
  PATH="$root/bin:$PATH" REPORTS_DIR="$root/reports" bash "$root/scripts/bench.sh" \
    --scenarios-dir "$root/scenarios" --output-csv "$root/results.csv"
  for id in pass fail; do
    seconds=$(awk -F, -v id="$id" '$2 == id {print $4}' "$root/results.csv")
    [[ "$seconds" =~ ^[0-9]+\.[0-9]$ ]]
    yq -o=json "$root/reports/scenario-$id/result.yaml" | jq -e --argjson seconds "$seconds" \
      '.duration_s == $seconds'
  done
  yq -e '.status == "PASS"' "$root/reports/scenario-pass/result.yaml"
  yq -e '.status == "FAIL" and .fail_stage == "cluster-up"' "$root/reports/scenario-fail/result.yaml"
  yq -e 'has("duration_s") == false' "$root/reports/scenario-authored/result.yaml"
  [ "$(cat "$root/reports/scenario-incomplete/result.yaml")" = "scenario_id: incomplete" ]
  [ "$(cat "$root/reports/scenario-corrupt/result.yaml")" = $'scenario_id: corrupt\nstatus: PASS\nasserts: [broken' ]
  [ "$(awk -F, '$2 == "corrupt" {print $3}' "$root/results.csv")" = FAIL ]
}
