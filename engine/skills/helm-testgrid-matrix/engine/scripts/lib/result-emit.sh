#!/usr/bin/env bash
# Source from run-scenario.sh and dispatch-swarm.sh. Keep values out of yq code.

# STATUS-VOCAB: PASS FAIL SKIP INTERRUPTED PARTIAL UNTESTED INCONCLUSIVE AUTHORED
_result_validate_status() {
  case "$1" in
    PASS|FAIL|SKIP|INTERRUPTED|PARTIAL|UNTESTED|INCONCLUSIVE|AUTHORED) return 0 ;;
    *) printf 'ERROR: invalid result status: %s\n' "$1" >&2; return 1 ;;
  esac
}

# Published reports carry labels, never the operator's absolute paths.
# Project label: path below the git top-level ("." at the root), else the directory name.
result_project_label() {
  local prefix
  if prefix=$(git -C "$1" rev-parse --show-prefix 2>/dev/null); then
    prefix=${prefix%/}
    printf '%s\n' "${prefix:-.}"
  else
    basename "$1"
  fi
}

# Scenario label: path below the project; the file name when it lies outside; relative input as is.
result_scenario_label() {
  case "$1" in
    "$2"/*) printf '%s\n' "${1#"$2"/}" ;;
    /*) basename "$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# Write beside the target so readers see either the old or the new document.
_result_write() {
  local file="$1" tmp="$1.tmp.$$"
  shift
  if yq -e "$@" > "$tmp" && mv -f "$tmp" "$file"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

result_init() {
  RESULT_ID="$2" RESULT_PATH="$3" RESULT_PROJECT="$4" RESULT_PROVIDER="$5" \
    RESULT_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)" _result_write "$1" -n '
      {
        "scenario_id": strenv(RESULT_ID),
        "scenario_path": strenv(RESULT_PATH),
        "project_dir": strenv(RESULT_PROJECT),
        "started_at": strenv(RESULT_TIME),
        "provider": strenv(RESULT_PROVIDER),
        "asserts": []
      } | (.scenario_id, .scenario_path, .project_dir, .provider) style="double"
    '
}

# file type status notes [depth_level] [detail JSON] [name] [pack]
result_emit_assert() {
  local detail="null"
  if ! [[ $2 =~ ^[a-z0-9_-]+$ ]]; then
    printf 'ERROR: invalid assert type: %s\n' "$2" >&2
    return 1
  fi
  _result_validate_status "$3" || return 1
  if [ -n "${6:-}" ]; then
    # jq accepts streams. Require a single JSON value before decoding with yq.
    if ! detail=$(jq -ce . <<< "$6" 2>/dev/null) || [[ $detail == *$'\n'* || -z $detail ]]; then
      printf 'WARN: omitting invalid assertion detail for %s\n' "$2" >&2
      detail="null"
    fi
  fi
  RESULT_TYPE="$2" RESULT_STATUS="$3" RESULT_NOTES="$4" RESULT_DEPTH="${5:-}" \
    RESULT_DETAIL="$detail" RESULT_NAME="${7:-}" RESULT_PACK="${8:-}" _result_write "$1" '
      .asserts += [{
        "type": strenv(RESULT_TYPE),
        "name": strenv(RESULT_NAME),
        "pack": strenv(RESULT_PACK),
        "status": strenv(RESULT_STATUS),
        "depth_level": strenv(RESULT_DEPTH),
        "detail": (strenv(RESULT_DETAIL) | from_json),
        "notes": strenv(RESULT_NOTES)
      } | del((.name, .pack, .depth_level) | select(. == ""))
        | del(.detail | select(. == null))
        | (.. | select(tag == "!!str")) style="double"]
    ' "$1"
}

# Publish timing and verdict together. $3 is a fixed yq expression from
# the caller. A backwards wall-clock adjustment must not give negative time.
_result_finish() {
  _result_validate_status "$2" || return 1
  RESULT_STATUS="$2" RESULT_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    _result_write "$1" '
      .status = strenv(RESULT_STATUS) |
      .finished_at = strenv(RESULT_TIME) |
      .duration_s = ((.finished_at | to_unix) - (.started_at | to_unix)) |
      (.duration_s | select(. < 0)) = 0 |
    '"$3" "$1"
}

_result_mark_failure() {
  RESULT_STAGE="$3" RESULT_MSG="$4" _result_finish "$1" "$2" '
    .fail_stage = strenv(RESULT_STAGE) |
    .fail_msg = strenv(RESULT_MSG) |
    (.fail_stage, .fail_msg) style="double"
  '
}

result_mark_failed() {
  _result_mark_failure "$1" FAIL "$2" "$3"
}

result_mark_interrupted() {
  _result_mark_failure "$1" INTERRUPTED signal "Interrupted by signal (SIGINT or SIGTERM)"
}

result_finalize() {
  RESULT_LOG="$3" _result_finish "$1" "$2" '
    .log_dir = strenv(RESULT_LOG) |
    .log_dir style="double"
  '
}

# Authored-only scenarios bypass the runner. Publish their evidence in one write.
result_write_authored() {
  RESULT_ID="$2" RESULT_PROVIDER="$3" RESULT_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    RESULT_MSG="authored-only provider $3; not executed" _result_write "$1" -n '
      {
        "scenario_id": strenv(RESULT_ID),
        "provider": strenv(RESULT_PROVIDER),
        "started_at": strenv(RESULT_TIME),
        "status": "AUTHORED",
        "fail_msg": strenv(RESULT_MSG),
        "asserts": []
      } | .scenario_id style="double"
    '
}

# A scenario that declares itself unsupported under a profile never reaches the runner.
# Publish the declared reason as a SKIP so the dashboard shows it. Never a PASS.
# file id provider reason
result_write_skip() {
  RESULT_ID="$2" RESULT_PROVIDER="$3" RESULT_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    RESULT_MSG="unsupported under a profile: $4" _result_write "$1" -n '
      {
        "scenario_id": strenv(RESULT_ID),
        "provider": strenv(RESULT_PROVIDER),
        "started_at": strenv(RESULT_TIME),
        "status": "SKIP",
        "fail_msg": strenv(RESULT_MSG),
        "asserts": []
      } | (.scenario_id, .fail_msg) style="double"
    '
}

# file run_id suite total pass fail skip newline-separated-id=status-pairs
result_write_run_summary() {
  local entry
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    [[ $entry == ?*=* ]] || return 1
    _result_validate_status "${entry#*=}" || return 1
  done <<< "$8"

  RESULT_RUN="$2" RESULT_SUITE="$3" RESULT_TOTAL="$4" RESULT_PASS="$5" \
    RESULT_FAIL="$6" RESULT_SKIP="$7" RESULT_ENTRIES="$8" \
    RESULT_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)" _result_write "$1" -n '
      {
        "run_id": strenv(RESULT_RUN),
        "suite": strenv(RESULT_SUITE),
        "timestamp_utc": strenv(RESULT_TIME),
        "total": env(RESULT_TOTAL),
        "pass": env(RESULT_PASS),
        "fail": env(RESULT_FAIL),
        "skip": env(RESULT_SKIP),
        "scenarios": (strenv(RESULT_ENTRIES) | split("\n") |
          map(select(. != "") | split("=") | {"id": .[0], "status": .[1]}))
      } | (.run_id, .suite, .scenarios[].id) style="double"
    '
}
