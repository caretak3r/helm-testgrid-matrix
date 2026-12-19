#!/usr/bin/env bash
# Idempotent scaffold of chart-test/ inside a consumer chart project dir.
# Usage: scaffold-chart-test.sh <project_dir>
set -euo pipefail

PROJECT_DIR="${1:?usage: scaffold-chart-test.sh <project_dir>}"
[ -d "$PROJECT_DIR" ] || { echo "ERROR: not a dir: $PROJECT_DIR" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TMPL="$SKILL_DIR/assets/helm-testgrid-matrix.yaml.tmpl"

# Get chart name from Chart.yaml for project.name in the suite config.
chart_name="unknown"
chart_rel="chart"
if [ -f "$PROJECT_DIR/Chart.yaml" ]; then
  chart_dir="$PROJECT_DIR"
  chart_rel="."
elif [ -f "$PROJECT_DIR/chart/Chart.yaml" ]; then
  chart_dir="$PROJECT_DIR/chart"
else
  chart_dir=""
fi
if [ -n "$chart_dir" ]; then
  if command -v yq >/dev/null 2>&1; then
    chart_name=$(yq '.name' "$chart_dir/Chart.yaml")
  else
    chart_name=$(grep -E '^name:' "$chart_dir/Chart.yaml" | head -1 | awk '{print $2}' | tr -d '"')
  fi
fi

created=()
for sub in chart-test chart-test/scenarios chart-test/fixtures chart-test/assertions chart-test/reports; do
  if [ ! -d "$PROJECT_DIR/$sub" ]; then
    mkdir -p "$PROJECT_DIR/$sub"
    created+=("$sub/")
  fi
done

CFG="$PROJECT_DIR/helm-testgrid-matrix.yaml"
if [ ! -f "$CFG" ]; then
  if [ -f "$TMPL" ]; then
    PROJECT_NAME="$chart_name" CHART_DIR="$chart_rel" envsubst < "$TMPL" > "$CFG"
  else
    cat > "$CFG" <<EOF
schema_version: 2
project: { name: "$chart_name" }
chart_dir: "$chart_rel"
registries: []
pull_secrets: []
dependencies: []
scenario_sources: []
values_map: chart-test/values-map.yaml
scenarios_dir: chart-test/scenarios
suites:
  pr-subset:        { tag_filter: [pr-subset],        max_minutes: 15 }
  nightly-full:     { tag_filter: [nightly] }
  customer-replica: { tag_filter: [customer-replica] }
EOF
  fi
  created+=("helm-testgrid-matrix.yaml")
fi

# .gitignore for reports
GI="$PROJECT_DIR/chart-test/.gitignore"
if [ ! -f "$GI" ]; then
  echo "reports/" > "$GI"
  created+=("chart-test/.gitignore")
fi

if [ ${#created[@]} -gt 0 ]; then
  echo "Scaffolded in $PROJECT_DIR:"
  for c in "${created[@]}"; do echo "  + $c"; done
else
  echo "chart-test/ scaffold already complete in $PROJECT_DIR (no-op)"
fi
