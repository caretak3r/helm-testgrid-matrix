#!/usr/bin/env bash
# Plan which integrations a Helm chart should be tested against.
#
# Usage: scan-chart.sh <chart_dir>
# Output (stdout): JSON {chart, version, kinds, signals, integrations[]}.
# Each integration is {primer, signals[], tier}. tier=authored-only means the
# integration needs a real cloud and cannot run on kind.
#
# Joins the introspect-chart.sh profile with references/signals.yaml.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAP="$SCRIPT_DIR/../references/signals.yaml"
command -v yq >/dev/null 2>&1 || { echo "ERROR: yq required" >&2; exit 1; }

profile=$("$SCRIPT_DIR/introspect-chart.sh" "${1:?usage: scan-chart.sh <chart_dir>}")

yq -o=json '.' "$MAP" | jq --argjson p "$profile" '
  . as $m
  | {
      chart: $p.name,
      version: $p.version,
      kinds: $p.kinds,
      signals: $p.signals,
      integrations: (
        [ $p.signals[] as $s
          | ($m.signals[$s] // error("signal \($s) has no entry in signals.yaml"))[]
          | {primer: ., signal: $s} ]
        | group_by(.primer)
        | map({
            primer: .[0].primer,
            signals: map(.signal),
            tier: (if .[0].primer | IN($m.authored_only[]) then "authored-only" else "live" end)
          })
      )
    }'
