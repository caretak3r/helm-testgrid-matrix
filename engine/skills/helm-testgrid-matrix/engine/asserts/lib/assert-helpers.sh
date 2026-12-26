#!/usr/bin/env bash
# assert-helpers.sh — Shared helper library for engine assertions.
# Source this file (no side effects on source): all helpers are pure function
# definitions with no execution at parse time.
#
# Functions:
#   wait_with_backoff   — Retry loop with exponential backoff + timeout ceiling
#   selector_for_release — Build app.kubernetes.io/instance=$RELEASE selector
#   release_pod_selectors — Namespace and selector pairs that find the release pods (instance label, then workload matchLabels)
#   parse_http_code      — Anchored, exact 3-digit %{http_code} parser
#   product_values_files — Resolve product.values to absolute file paths
#
# Source this from your assert script:
#   source "${BASH_SOURCE[0]%/*}/lib/assert-helpers.sh" 2>/dev/null ||
#     source "$(dirname "$(readlink -f "$0")")/lib/assert-helpers.sh"

# ──────────────────────────────────────────────────────────────────────
# wait_with_backoff  —  Retry a probe command with exponential backoff.
#
# Usage:  wait_with_backoff <retries> <timeout_seconds> -- <cmd> [args...]
#
#   retries         — Number of retry attempts AFTER the initial try.
#                     retries=0 → single attempt (no retry).
#                     Defaults to 0 if empty/unset.
#   timeout_seconds — Maximum total elapsed wall-clock time (integer seconds).
#                     The loop stops when this ceiling is reached, even if
#                     retries remain.  Defaults to 30s if empty/unset.
#   cmd [args...]   — Probe command argv. It returns 0 on success, non-zero on
#                     failure. Arguments are executed directly, with no shell
#                     evaluation.
#
#   Returns: 0 if cmd succeeds within budget; non-zero if budget exhausted.
#
#   Test injection: set WAIT_BACKOFF_SLEEP_CMD to a stub (e.g. 'true' or
#   'echo $1 >> log') before calling.  Default is 'sleep'.
# ──────────────────────────────────────────────────────────────────────
wait_with_backoff() {
  local retries="${1:-0}"
  local timeout_sec="${2:-30}"
  local sleep_cmd="${WAIT_BACKOFF_SLEEP_CMD:-sleep}"
  shift 2 || true
  [ "${1:-}" = "--" ] && shift

  # Validate numeric inputs
  case "$retries" in
    ''|*[!0-9]*) retries=0 ;;
  esac
  case "$timeout_sec" in
    ''|*[!0-9]*) timeout_sec=30 ;;
  esac

  if [ "$#" -eq 0 ]; then
    echo "wait_with_backoff: no probe command provided" >&2
    return 1
  fi

  local attempt=0
  local max_attempts=$((retries + 1))
  local start_time
  start_time=$(date +%s 2>/dev/null || printf '%s' "$SECONDS")

  while [ "$attempt" -lt "$max_attempts" ]; do
    # Check timeout ceiling before each attempt
    local now elapsed
    now=$(date +%s 2>/dev/null || printf '%s' "$SECONDS")
    elapsed=$((now - start_time))
    if [ "$elapsed" -ge "$timeout_sec" ]; then
      echo "wait_with_backoff: timeout ($timeout_sec s) reached after $attempt attempt(s)" >&2
      return 1
    fi

    # Execute probe
    if "$@" 2>/dev/null; then
      return 0
    fi

    attempt=$((attempt + 1))

    # No sleep after the last attempt
    if [ "$attempt" -ge "$max_attempts" ]; then
      break
    fi

    # Cap before shifting so long waits cannot overflow at attempt 64.
    local delay=30
    if [ "$attempt" -le 5 ]; then
      delay=$(( 1 << (attempt - 1) ))
    fi

    # Ensure we don't sleep past the timeout ceiling
    now=$(date +%s 2>/dev/null || printf '%s' "$SECONDS")
    elapsed=$((now - start_time))
    local remaining=$((timeout_sec - elapsed))
    if [ "$remaining" -le 0 ]; then
      echo "wait_with_backoff: timeout ($timeout_sec s) reached" >&2
      return 1
    fi
    [ "$delay" -gt "$remaining" ] && delay=$remaining

    # Invoke sleep through the test seam. Simple commands receive the delay as
    # argv; inline test stubs that reference $1 run under bash -c.
    case "$sleep_cmd" in
      *[[:space:]]*) bash -c "$sleep_cmd" _ "$delay" 2>/dev/null || true ;;
      *) "$sleep_cmd" "$delay" 2>/dev/null || true ;;
    esac
    if [ -n "${WAIT_BACKOFF_SLEEP_CMD:-}" ] && [ "$sleep_cmd" != "sleep" ]; then
      start_time=$((start_time - delay))
    fi
  done

  return 1
}

# ──────────────────────────────────────────────────────────────────────
# selector_for_release  —  Build a release-scoped label selector.
#
# Usage:  selector_for_release [extra_selector]
#
#   extra_selector — Optional additional selector (e.g. 'app=nginx').
#                    If provided, AND-combined with the release selector.
#
#   RELEASE env var MUST be set and non-empty.
#
#   Outputs:  app.kubernetes.io/instance=<RELEASE>[,<extra_selector>]
#   Returns:  0 on success; 1 if RELEASE is unset/empty.
# ──────────────────────────────────────────────────────────────────────
selector_for_release() {
  local extra="${1:-}"

  if [ -z "${RELEASE:-}" ]; then
    echo "selector_for_release: RELEASE is not set" >&2
    return 1
  fi

  local sel="app.kubernetes.io/instance=${RELEASE}"
  if [ -n "$extra" ]; then
    sel="${sel},${extra}"
  fi

  printf '%s' "$sel"
}

# ──────────────────────────────────────────────────────────────────────
# release_pod_selectors  —  Where and how to find the release pods.
#
# Usage:  release_pod_selectors <namespace>
#
#   RELEASE env var MUST be set. KUBE_CONTEXT, when set, picks the context.
#
#   Order: the default selector (selector_for_release) in <namespace> wins
#   when it finds pods. When it finds none, read the release manifest
#   (helm get manifest) and take spec.selector.matchLabels of each
#   Deployment, StatefulSet and DaemonSet, in the namespace of that
#   workload (metadata.namespace, default <namespace>). Pods of all those
#   workloads count (union).
#
#   Foreign-pod guard (fallback only): each pod found must be owned by its
#   workload: a StatefulSet or DaemonSet by name, or a ReplicaSet that a
#   Deployment of that name owns. One pod of another owner fails the lookup.
#
#   Outputs:  one "<namespace><TAB><selector>" per line, only pairs that
#             find pods.
#   Returns:  0 when at least one pair finds pods.
#             1 when no selector finds pods; stderr names every selector tried.
#             2 when the foreign-pod guard fires (a pod of another owner, or
#               the owner cannot be checked); stderr names the pod. Pods
#               exist, so a caller MUST fail on 2 and MUST NOT report "no pods".
# ──────────────────────────────────────────────────────────────────────
release_pod_selectors() {
  local ns="$1" default tried found=0
  local kargs=() hargs=()
  default=$(selector_for_release) || return 1
  if [ -n "${KUBE_CONTEXT:-}" ]; then
    kargs+=(--context "$KUBE_CONTEXT")
    hargs+=(--kube-context "$KUBE_CONTEXT")
  fi

  if [ -n "$(kubectl "${kargs[@]}" get pods -n "$ns" -l "$default" -o name 2>/dev/null)" ]; then
    printf '%s\t%s\n' "$ns" "$default"
    return 0
  fi

  # shortcut: matchLabels only; read matchExpressions when a chart needs it
  local wl
  wl=$(helm "${hargs[@]}" get manifest "$RELEASE" -n "$ns" 2>/dev/null \
    | NS_DEFAULT="$ns" yq 'select(.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet")
          | (.metadata.namespace // env(NS_DEFAULT)) + "|"
            + (.spec.selector.matchLabels // {}
               | to_entries | map(.key + "=" + (.value | tostring)) | join(",")) + "|"
            + .kind + "|" + (.metadata.name // "")' 2>/dev/null \
    | sort -u || true)

  tried="'${default}'"
  local wns sel kind name pods owners pod owner rs_lines="" rs_nss="" rs_json seen=""
  while IFS='|' read -r wns sel kind name; do
    [ -n "$sel" ] && [ "$wns" != "---" ] || continue
    tried="${tried}, '${sel}'"
    pods=$(kubectl "${kargs[@]}" get pods -n "$wns" -l "$sel" -o json 2>/dev/null) || continue
    owners=$(jq -r '.items[] | .metadata.name + "|"
        + ([.metadata.ownerReferences[]? | select(.controller == true)][0]
           | if . then .kind + "/" + .name else "none" end)' <<< "$pods" 2>/dev/null) || continue
    [ -n "$owners" ] || continue

    if [ "$kind" = "Deployment" ] && [ "${rs_nss#*|"$wns"|}" = "$rs_nss" ]; then
      rs_json=$(kubectl "${kargs[@]}" get rs -n "$wns" -o json 2>/dev/null) || {
        echo "cannot list replicasets in ns/$wns to check the owner of the release pods" >&2
        return 2
      }
      rs_nss="${rs_nss}|${wns}|"
      rs_lines="${rs_lines}"$'\n'$(jq -r --arg ns "$wns" '.items[] | $ns + "|" + .metadata.name + "|"
          + ([.metadata.ownerReferences[]? | select(.controller == true)][0]
             | if . then .kind + "/" + .name else "none" end)' <<< "$rs_json")
    fi

    while IFS='|' read -r pod owner; do
      if [ "$kind" = "Deployment" ] && [ "${owner%%/*}" = "ReplicaSet" ]; then
        grep -Fxq -- "${wns}|${owner#*/}|Deployment/${name}" <<< "$rs_lines" && continue
      elif [ "$kind" != "Deployment" ] && [ "$owner" = "${kind}/${name}" ]; then
        continue
      fi
      echo "pods of another owner match selector '${sel}' in ns/${wns} (${pod} owned by ${owner}); set an explicit pod selector in the scenario" >&2
      return 2
    done <<< "$owners"

    case "$seen" in *"|${wns}|${sel}|"*) ;; *)
      seen="${seen}|${wns}|${sel}|"
      printf '%s\t%s\n' "$wns" "$sel"
      found=1 ;;
    esac
  done <<< "$wl"

  if [ "$found" -eq 0 ]; then
    echo "no release pods in ns/$ns; tried selectors: $tried (default, then workload matchLabels from helm get manifest)" >&2
    return 1
  fi
}

# ──────────────────────────────────────────────────────────────────────
# parse_http_code  —  Anchored, exact 3-digit HTTP status-code parser.
#
# Usage:  parse_http_code <raw_curl_output>
#
#   raw_curl_output — The captured stdout from a curl invocation that used
#                     -w '%{http_code}' (and ideally -o /dev/null).
#
#   The parser extracts the LAST line/word as the %{http_code} value and
#   validates it is exactly three decimal digits (100–999).
#
#   Outputs the 3-digit code on stdout.
#   Returns 0 if a valid code was extracted; non-zero otherwise.
#
#   What it REJECTS (no false-PASS):
#     • Codes embedded in response body (e.g. "error 200 occurred")
#     • Non-anchored multi-digit noise (e.g. "2001", "12003")
#     • Empty / whitespace-only / non-numeric input
# ──────────────────────────────────────────────────────────────────────
parse_http_code() {
  local raw="$1"

  # Strip trailing whitespace, then extract the last whitespace-delimited token.
  # This is the anchored position: %{http_code} from curl -w is the final token.
  local code
  code=$(printf '%s' "$raw" | sed -e 's/[[:space:]]*$//' | awk '{print $NF}')

  # Must be exactly 3 decimal digits (100–999).
  # Anchored regex: start-of-string, three digits, end-of-string.
  if ! printf '%s' "$code" | grep -qE '^[0-9]{3}$'; then
    echo "parse_http_code: invalid or missing HTTP status code '${code}'" >&2
    return 1
  fi

  printf '%s' "$code"
  return 0
}

# ──────────────────────────────────────────────────────────────────────
# product_values_files  —  Resolve product.values to absolute file paths.
#
# Usage:  product_values_files <scenario_file>
#
#   scenario_file — Path to the scenario YAML file containing product.values.
#
#   Reads product.values from the scenario (accepts string or non-empty list).
#   Resolves relative paths against ${PROJECT_DIR:-$PWD}.
#   Drops empty/null entries.
#   Outputs one absolute path per line in declared order.
#   Returns 0 on success; no output for unset/null/empty product.values.
# ──────────────────────────────────────────────────────────────────────
product_values_files() {
  local scenario="$1"
  local vf
  # Normalize to list: handles both string and array forms
  while IFS= read -r vf; do
    # Skip empty/null entries
    if [ -z "$vf" ] || [ "$vf" = "null" ]; then
      continue
    fi
    # Resolve to absolute path
    case "$vf" in
      /*) printf '%s\n' "$vf" ;;
      *) printf '%s\n' "${PROJECT_DIR:-$PWD}/$vf" ;;
    esac
  done < <(yq '.product.values // [] | [.] | flatten | .[]' "$scenario" 2>/dev/null || true)
}

# ──────────────────────────────────────────────────────────────────────
# resource_lookup  —  Look an object up by name and tell "absent" from "unreadable".
#
# Usage:  rc=0; resource_lookup kctl -n "$NS" get secret "$NAME" || rc=$?
#
#   returns 0 — the object exists
#   returns 1 — the API server answered NotFound (the object is genuinely absent)
#   returns 2 — anything else (forbidden, unreachable API, bad context): the
#               kubectl error is relayed on stderr. Callers must FAIL; treating
#               it as absent turns an outage into a SKIP or a vacuous PASS.
resource_lookup() {
  local err
  if err=$("$@" -o name 2>&1 >/dev/null); then
    return 0
  fi
  case "$err" in
    *"(NotFound)"*) return 1 ;;
  esac
  printf '%s\n' "$err" >&2
  return 2
}

# ──────────────────────────────────────────────────────────────────────
# count_rendered_docs  —  Number of non-empty documents in a rendered file.
#
# Usage:  n=$(count_rendered_docs <file>)
#
# yq <= 4.45.2 emits an extra empty document for `select(di == N) | .x // ""`,
# so per-document checks skip every document and exit 0 without checking
# anything. Fail closed: on an older (or unparseable) yq print FAIL to stderr
# and report 0 documents, which every caller already treats as a failure.
# ──────────────────────────────────────────────────────────────────────
YQ_MIN_VERSION="4.45.3"
count_rendered_docs() {
  local file="$1" have
  have=$(yq --version 2>/dev/null | sed -nE 's/.*version v?([0-9]+\.[0-9]+\.[0-9]+).*/\1/p')
  if [ -z "$have" ] || [ "$(printf '%s\n%s\n' "$YQ_MIN_VERSION" "$have" | sort -V | head -n1)" != "$YQ_MIN_VERSION" ]; then
    echo "FAIL: yq >= $YQ_MIN_VERSION is required (found: ${have:-unknown}); older yq skips every rendered document and would report a false PASS" >&2
    echo 0
    return 0
  fi
  yq '.kind // ""' "$file" 2>/dev/null | grep -Evc '^$|^null$|^---$' || true
}

# Empty documents still occupy a yq document index. A count of non-empty
# documents is only a preflight check, not an upper bound on those indices.
rendered_doc_indices() {
  if [ "$(count_rendered_docs "$1")" -eq 0 ]; then
    echo "FAIL: no documents found in rendered output" >&2
    return 1
  fi
  yq -N 'select(.kind) | di' "$1"
}

# Return the yq path to the object with the pod's metadata and spec.
pod_template_path() {
  case "$1" in
    Pod) echo . ;;
    CronJob) echo .spec.jobTemplate.spec.template ;;
    Deployment|StatefulSet|DaemonSet|Job|ReplicaSet) echo .spec.template ;;
    *) return 1 ;;
  esac
}

# ──────────────────────────────────────────────────────────────────────
# release_manifest  —  The rendered manifest of the installed release.
#
# Usage:  release_manifest <namespace>
#
#   RELEASE env var MUST be set. KUBE_CONTEXT, when set, picks the context.
#
#   Outputs:  helm get manifest <RELEASE> -n <namespace> (multi-document YAML)
#   Returns:  0 on success; 1 when RELEASE is unset or helm fails. Then
#             stderr names the cause.
# ──────────────────────────────────────────────────────────────────────
release_manifest() {
  local ns="${1:-}" hargs=()
  if [ -z "${RELEASE:-}" ]; then
    echo "release_manifest: RELEASE is not set" >&2
    return 1
  fi
  [ -z "${KUBE_CONTEXT:-}" ] || hargs+=(--kube-context "$KUBE_CONTEXT")
  if ! helm "${hargs[@]}" get manifest "$RELEASE" -n "$ns"; then
    echo "release_manifest: helm get manifest $RELEASE -n $ns failed" >&2
    return 1
  fi
}

# ──────────────────────────────────────────────────────────────────────
# release_objects  —  Live objects of a release, with or without the
#                     instance label.
#
# Usage:  release_objects <namespace> <Kind[,Kind...]> [json|yaml]
#
#   RELEASE env var MUST be set. KUBE_CONTEXT, when set, picks the context.
#   Kinds are singular Kind names in any case (Deployment, deployment), comma
#   separated. Short or plural names (deploy, svc, sa) work in step (a) but do
#   not match the manifest in step (b), which compares the Kind exactly.
#
#   Result = union, one entry for each API group + kind + namespace + name, of:
#     (a) live objects of the kinds in <namespace> that match
#         selector_for_release, and
#     (b) live objects of the kinds that the release manifest names, each in
#         its own metadata.namespace (default <namespace>). A manifest object
#         that is not live (NotFound) is left out.
#   Step (b) reads each manifest document with its own apiVersion, so two API
#   groups with one kind (Istio and Gateway API "Gateway") stay apart.
#
#   Outputs:  one List {"apiVersion":"v1","kind":"List","items":[...]}; JSON
#             by default, YAML when the third argument is "yaml". No objects
#             gives an empty List; the caller decides if that is a failure.
#   Returns:  0 on success; 1 when RELEASE is unset, the manifest cannot be
#             read, or a kubectl call fails (NotFound in (b) is not a failure).
#             Then stderr names the cause and stdout stays empty.
# ──────────────────────────────────────────────────────────────────────
release_objects() {
  local ns="${1:-}" kinds="${2:-}" fmt="${3:-json}"
  local sel live manifest docs wanted found="" kargs=()
  if [ -z "${RELEASE:-}" ]; then
    echo "release_objects: RELEASE is not set" >&2
    return 1
  fi
  if [ -z "$ns" ] || [ -z "$kinds" ]; then
    echo "release_objects: usage: release_objects <namespace> <Kind[,Kind...]> [json|yaml]" >&2
    return 1
  fi
  [ -z "${KUBE_CONTEXT:-}" ] || kargs+=(--context "$KUBE_CONTEXT")
  sel=$(selector_for_release) || return 1

  # shortcut: (a) reads <namespace> only; widen when a chart labels objects in other namespaces
  if ! live=$(kubectl "${kargs[@]}" get "$kinds" -n "$ns" -l "$sel" -o json); then
    echo "release_objects: kubectl get $kinds -n $ns -l $sel failed" >&2
    return 1
  fi
  manifest=$(release_manifest "$ns") || return 1
  wanted=$(printf '%s' "$kinds" | tr '[:upper:]' '[:lower:]')
  # kubectl rejects -n <ns> for a document with another namespace, so each document
  # carries its namespace and the call has no -n.
  # shellcheck disable=SC2016  # yq binds $d to the current document.
  docs=$(printf '%s\n' "$manifest" | WANTED="$wanted" NS="$ns" yq -o json -I0 \
    'select(.kind) | . as $d | select((env(WANTED) | split(",")) | any_c(. == ($d.kind | downcase)))
     | .metadata.namespace = (.metadata.namespace // strenv(NS))') \
    || { echo "release_objects: cannot parse the manifest of release $RELEASE" >&2; return 1; }
  if [ -n "$docs" ]; then
    if ! found=$(printf '%s\n' "$docs" \
          | kubectl "${kargs[@]}" get -f - -o json --ignore-not-found); then
      echo "release_objects: kubectl get of the manifest objects of release $RELEASE failed" >&2
      return 1
    fi
  fi

  # yq reads JSON and YAML; a single object (no List) and an empty reply both work.
  local live_j found_j list
  if ! live_j=$(printf '%s\n' "$live" | yq -o json -I0 '.') \
      || ! found_j=$(printf '%s\n' "$found" | yq -o json -I0 '.'); then
    echo "release_objects: cannot read the kubectl reply" >&2
    return 1
  fi
  list=$(printf '%s\n%s\n' "$live_j" "$found_j" \
    | jq -sc '{apiVersion: "v1", kind: "List",
               items: ([.[] | (.items // [.])[] | select(. != null)]
                       | unique_by([(.apiVersion // "" | split("/") | if length > 1 then .[0] else "" end),
                                  .kind, (.metadata.namespace // ""), .metadata.name]))}') \
    || { echo "release_objects: cannot read the kubectl reply" >&2; return 1; }
  if [ "$fmt" = "yaml" ]; then
    printf '%s\n' "$list" | yq -P
  else
    printf '%s\n' "$list"
  fi
}
