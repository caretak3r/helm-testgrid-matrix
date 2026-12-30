#!/usr/bin/env bash
# Sourced by run-scenario.sh with pipefail and the scenario's kubectl_ctx.
# Keep manifests off the command line and out of the report. Only identities,
# operations and JSON Pointer paths leave the comparison.

# Accept one object, multiple documents, or a Kubernetes List. A successful
# --ignore-not-found read can also return no documents at all.
_drift_objects() {
  jq -cs --arg source "$1" --arg ns "$2" '
    def resources:
      .[] | if .kind == "List" then
        if (.items | type) == "array" then .items[] else error("invalid list") end
      else . end |
      select($source != "render" or .metadata.annotations["helm.sh/hook"] == null) |
      if .metadata.namespace == "" then del(.metadata.namespace) else . end |
      if all((.apiVersion, .kind, .metadata.name); type == "string" and length > 0)
        and (.metadata.namespace == null or (.metadata.namespace | type) == "string")
      then . else error("invalid object identity") end;
    reduce resources as $obj ({};
      ($obj | [.apiVersion, .kind, (.metadata.namespace // $ns), .metadata.name] | tojson) as $key |
      if has($key) then error("duplicate object identity") else .[$key] = $obj end)'
}

# stdin contains two maps keyed by resource identity, in render and live order.
_render_diff() {
  jq -s --arg ns "$1" '
    def normalize:
      del(.status, .metadata.namespace, .metadata.uid, .metadata.resourceVersion,
          .metadata.generation, .metadata.creationTimestamp, .metadata.managedFields,
          .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"],
          .metadata.annotations["deployment.kubernetes.io/revision"],
          .metadata.annotations["meta.helm.sh/release-name"],
          .metadata.annotations["meta.helm.sh/release-namespace"]) |
      if .metadata.labels["app.kubernetes.io/managed-by"] == "Helm"
        then del(.metadata.labels["app.kubernetes.io/managed-by"]) else . end |
      reduce (["metadata","annotations"], ["metadata","labels"],
              ["spec","template","metadata","annotations"], ["spec","template","metadata","labels"]) as $p
        (.; if (try getpath($p) catch 0) | . == null or . == {} then delpaths([$p]) else . end) |
      if .kind == "Secret" then del(.data, .stringData) else . end;

    def changes($a; $b; $path):
      if $a == $b then empty
      elif ($a|type) == ($b|type) and ($a|type|IN("object","array")) then
        (($a|keys) + ($b|keys) | unique[]) as $k |
        ($path + "/" + ($k|tostring|gsub("~";"~0")|gsub("/";"~1"))) as $p |
        if ($a|has($k)|not) then {op:"add", path:$p}
        elif ($b|has($k)|not) then {op:"remove", path:$p}
        else changes($a[$k]; $b[$k]; $p) end
      else {op:"replace", path:$path} end;

    .[1] as $live |
    [ .[0] | to_entries[] | $live[.key] as $got | .value | . as $want |
      {apiVersion, kind, name:.metadata.name,
       namespace:(if $got then $got.metadata.namespace else .metadata.namespace // $ns end)} +
      (if $got == null then {missing:true}
       else [changes(($want|normalize); ($got|normalize); "")] |
         select(length > 0) | {changes:.} end)
    ] as $diff |
    {status:(if $diff == [] then "match" else "drift" end), rendered:(.[0]|length), differences:$diff}'
}

# Read the live objects from stdin identities. One kubectl call makes one
# request per object, so --request-timeout alone gives no total limit. Run
# kubectl_ctx in the background and stop it at the deadline; return 124 then.
# The background job is a subshell around kubectl, so kill its child first.
# kubectl writes stderr to a file: bash then cannot print "Terminated" for the
# killed job. The file reaches stderr again unless the deadline killed kubectl.
# This runs as a pipeline stage, where SIGINT has its default action. The trap
# removes both files on SIGINT, and every return restores that default.
_drift_live_read() {
  local limit=$1 per=10 out err pid rc
  local deadline=$((SECONDS + limit + 1)) # SECONDS has 1 s steps: stop after limit to limit+1 s
  ((limit < per)) && per=$limit
  out=$(mktemp) || return 1
  err=$(mktemp) || { rm -f "$out"; return 1; }
  trap 'rm -f "$out" "$err"; exit 130' INT
  kubectl_ctx get -f - -o json --ignore-not-found "--request-timeout=${per}s" <&0 > "$out" 2> "$err" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if ((SECONDS >= deadline)); then
      pkill -P "$pid" 2>/dev/null || true
      kill "$pid" 2>/dev/null || true
      { wait "$pid" || true; } 2>/dev/null
      rm -f "$out" "$err"
      trap - INT
      return 124
    fi
    sleep 0.1
  done
  wait "$pid" && rc=0 || rc=$?
  cat "$err" >&2
  ((rc == 0)) && cat "$out"
  rm -f "$out" "$err"
  trap - INT
  return "$rc"
}

# Read only named resources. Supply the default namespace on each reference
# because a global -n would reject charts with explicit sibling namespaces.
# CTS_RENDER_DRIFT_TIMEOUT (seconds, default 120) limits the whole live read.
capture_render_drift() {
  local ns=$1 out=$2 reason=$3 rendered live report live_rc
  local limit=${CTS_RENDER_DRIFT_TIMEOUT:-120}
  [[ $limit =~ ^[1-9][0-9]{0,5}$ ]] || limit=120
  if [[ -z $reason ]]; then
    if ! rendered=$(yq -o=json -I0 'select(. != null)' - | _drift_objects render "$ns"); then
      reason="invalid-render"
    elif [[ $rendered == '{}' ]]; then
      reason="no-resources"
    elif live=$(jq -c --arg ns "$ns" '.[] | {apiVersion,kind,
        metadata:{name:.metadata.name, namespace:(.metadata.namespace // $ns)}}' <<< "$rendered" |
        _drift_live_read "$limit"); live_rc=$?; ((live_rc != 0)); then
      if ((live_rc == 124)); then reason="live-read-timeout"; else reason="live-read-failed"; fi
    elif ! live=$(_drift_objects live "$ns" <<< "$live"); then
      reason="invalid-live-data"
    elif ! report=$(printf '%s\n%s\n' "$rendered" "$live" | _render_diff "$ns" | yq -p=json -o=yaml -P '.'); then
      reason="comparison-failed"
    fi 2>/dev/null
  fi
  if [[ -n $reason ]]; then
    echo "WARN: render drift unavailable ($reason)" >&2
    printf 'status: unavailable\nreason: %s\n' "$reason" > "$out"
  else
    printf '%s\n' "$report" > "$out"
  fi
}
