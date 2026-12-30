#!/usr/bin/env bash
# Run ONE scenario end-to-end: cluster up → preinstall → product chart → asserts.
# Emits result.yaml + artifacts/ bundle under $REPORTS_DIR/scenario-<id>-<ts>/.
#
# Artifact bundle (self-contained for re-application from artifacts alone):
#   artifacts/scenario.yaml           — scenario with bundle-relative paths (./chart, ./fixtures/<name>)
#   artifacts/chart/                  — vendored Helm chart (verbatim copy from source)
#   artifacts/applied-overrides.yaml  — helm_values map (single merged) + raw_manifest_refs seq
#   artifacts/fixtures/               — byte-identical copies of ALL referenced fixture files
#   artifacts/manifests/              — kubectl get -o yaml dumps of created resources
#   artifacts/render-drift.yaml       — changed field paths after product installation
#   artifacts/versions.json           — {helm, kubectl, kind, minikube, k8s_server}
#   artifacts/logs/                   — all captured logs
#
# Usage:   run-scenario.sh <scenario.yaml>
# Env:
#   KEEP_CLUSTER=1     keep cluster on success (default)
#   KEEP_CLUSTER=0     tear down cluster on success
#   KEEP_ON_FAILURE=0  tear down on failure/signal (default)
#   KEEP_ON_FAILURE=1  keep cluster on failure/signal for debugging
#   REPORTS_DIR      override reports root (default: $PROJECT_DIR/chart-test/reports
#                    if PROJECT_DIR has chart-test/, else $ROOT_DIR/reports)
set -euo pipefail

# ---- Usage banner (checked before bash version preflight so --help always works) ----
usage() {
  cat <<EOF
Usage: $(basename "$0") <scenario.yaml> [OPTIONS]

Run a single scenario end-to-end: cluster up → preinstall → product chart → asserts.
Emits result.yaml + artifacts/ bundle under the reports directory.

Options:
  --help    Show this usage banner and exit

Environment:
  KEEP_CLUSTER      1 = keep cluster after successful run (default), 0 = tear down
  KEEP_ON_FAILURE   1 = keep cluster on failure/signal, 0 = tear down (default)
  REPORTS_DIR    Override reports root directory
  PROJECT_DIR    Consumer chart project root (for path resolution)
  CLUSTER_NAME   Cluster name (must match ^helm-testgrid-matrix-[a-z0-9-]+\$)
  PROVIDER       Cluster provider: kind|minikube|k3d (from scenario YAML)
EOF
  exit 0
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage
fi

# ---- Bash version preflight (VAL-ENGINE-039) ----
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
  echo "ERROR: bash >= 4 required (running ${BASH_VERSION:-unknown})." >&2
  echo "       Install modern bash: brew install bash" >&2
  echo "       Then re-run with: /opt/homebrew/bin/bash $0 $*" >&2
  exit 1
fi

SCENARIO="${1:?usage: run-scenario.sh <scenario.yaml>}"
[ -f "$SCENARIO" ] || { echo "ERROR: scenario not found: $SCENARIO" >&2; exit 1; }
command -v yq   >/dev/null 2>&1 || { echo "ERROR: yq required" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$ENGINE_DIR/.." && pwd)"
ASSERTS_DIR="$ENGINE_DIR/asserts"

restore_original_context() {
  if [[ -n "$EXPANDED_SCENARIO" ]]; then rm -f "$EXPANDED_SCENARIO"; fi
  if [[ -n ${CTS_RUN_KUBECONFIG:-} ]]; then rm -f "$CTS_RUN_KUBECONFIG"; fi
  if [ -n "${ORIGINAL_KUBE_CONTEXT:-}" ]; then
    current="$(kubectl config current-context 2>/dev/null || echo "")"
    if [ "$current" != "$ORIGINAL_KUBE_CONTEXT" ]; then
      kubectl config use-context "$ORIGINAL_KUBE_CONTEXT" >/dev/null 2>&1 || true
    fi
  fi
}

# Default cluster name satisfies ^helm-testgrid-matrix-[a-z0-9-]+$
CLUSTER_NAME="${CLUSTER_NAME:-helm-testgrid-matrix-default}"
# KEEP_CLUSTER=1 means keep cluster (default), =0 means tear it down.
KEEP_CLUSTER="${KEEP_CLUSTER:-1}"
# KEEP_ON_FAILURE=0 means tear down on failure/signal by default.
KEEP_ON_FAILURE="${KEEP_ON_FAILURE:-0}"
export KEEP_CLUSTER
export KEEP_ON_FAILURE

# Interrupt guard: prevents fail() from overwriting INTERRUPTED with FAIL
# when set -e races the SIGINT trap handler (VAL-ENGINE-027).
_interrupted=0

# Source the shared prefix guard — exits 1 if CLUSTER_NAME doesn't match ^helm-testgrid-matrix-[a-z0-9-]+$
. "$SCRIPT_DIR/lib/prefix-check.sh"
. "$SCRIPT_DIR/lib/redact-secrets.sh"
. "$SCRIPT_DIR/lib/render-drift.sh"
. "$SCRIPT_DIR/lib/scenario-packs.sh"
. "$SCRIPT_DIR/lib/product-intents.sh"

# Resolve PROJECT_DIR (same logic as apply-scenario.sh; could share but keep
# explicit for greppability).
resolve_project_dir() {
  local d; d="$(cd "$(dirname "$SCENARIO")" && pwd)"
  while [ "$d" != "/" ]; do
    [ -f "$d/helm-testgrid-matrix.yaml" ] && { echo "$d"; return; }
    d="$(dirname "$d")"
  done
  local s; s="$(cd "$(dirname "$SCENARIO")" && pwd)"
  echo "$(cd "$s/../.." && pwd)"
}
PROJECT_DIR="${PROJECT_DIR:-$(resolve_project_dir)}"
export PROJECT_DIR
SOURCE_SCENARIO=$SCENARIO
EXPANDED_SCENARIO=""
ASSERTION_PACKS=()
plan=$(scenario_pack_plan "$SCENARIO" "$PROJECT_DIR")
if [[ -n "$plan" ]]; then
  EXPANDED_SCENARIO=$(mktemp)
  trap 'rm -f "$EXPANDED_SCENARIO"' EXIT
  SCENARIO="$EXPANDED_SCENARIO"
  yq -p=json -o=yaml -e '.scenario' <<< "$plan" > "$SCENARIO"
  mapfile -t ASSERTION_PACKS < <(jq -r '.assertion_packs[]' <<< "$plan")
  unset plan
  require_pack_assertion_files "$SCENARIO" "${#ASSERTION_PACKS[@]}"
fi
command -v helm >/dev/null 2>&1 || { echo "ERROR: helm required" >&2; exit 1; }

resolve_path() {
  case "$1" in /*) echo "$1" ;; *) echo "$PROJECT_DIR/$1" ;; esac
}

SCEN_ID=$(yq   '.id'              "$SCENARIO")
# Same pattern as scenario.schema.json; SCEN_ID becomes a host path component.
if ! [[ "$SCEN_ID" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
  echo "ERROR: scenario id must match ^[a-z0-9][a-z0-9-]*\$ (got: $SCEN_ID)" >&2
  exit 1
fi
PROVIDER=$(yq  '.cluster.provider' "$SCENARIO")
K8S_VER=$(yq  '.cluster.k8s_version // ""' "$SCENARIO")
KIND_CFG=$(yq  '.cluster.config // ""'      "$SCENARIO")
PRODUCT_CHART=$(yq    '.product.chart'     "$SCENARIO")
PRODUCT_RELEASE=$(yq  '.product.release'   "$SCENARIO")
PRODUCT_NS=$(yq       '.product.namespace' "$SCENARIO")
# Normalize product.values to array (string or list → array of paths)
PRODUCT_VALUES_FILES=()
while IFS= read -r vf; do
  [ -n "$vf" ] && [ "$vf" != "null" ] && PRODUCT_VALUES_FILES+=("$vf")
done < <(yq '.product.values // [] | [.] | flatten | .[]' "$SCENARIO")
# Bundle fixture name per values file: basename, or <index>-basename when an
# earlier entry already used that basename. Copy and replay rewrite share it.
PRODUCT_VALUES_FIXTURES=()
for _vi in "${!PRODUCT_VALUES_FILES[@]}"; do
  _vb=$(basename "${PRODUCT_VALUES_FILES[$_vi]}")
  for _seen in "${PRODUCT_VALUES_FIXTURES[@]}"; do
    if [ "$_seen" = "$_vb" ]; then _vb="${_vi}-${_vb}"; break; fi
  done
  PRODUCT_VALUES_FIXTURES+=("$_vb")
done

_validate_assert_field() {
  local field="$1"
  local value="${2:-}"

  if [ -z "$value" ] || [ "$value" = "null" ]; then
    return 0
  fi

  case "$value" in
    *\"*|*"'"*|*\`*|*\$*|*\;*|*\&*|*\|*|*\<*|*\>*|*$'\n'*|*$'\r'*|*$'\t'*|*..*) ;;
    # Set-based selectors are passed to kubectl as one quoted -l argument.
    *'('*|*')'*|*','*|*'!'*|*' '*)
      [[ "$field" == *.selector && "$value" == *[[:alnum:]]* ]] && return 0
      ;;
    *) return 0 ;;
  esac
  echo "ERROR: assert field '$field' contains disallowed characters: $value" >&2
  return 1
}

validate_assert_fields() {
  _validate_assert_field "product.release" "$PRODUCT_RELEASE"
  _validate_assert_field "product.namespace" "$PRODUCT_NS"

  local assert_count
  assert_count=$(yq '.asserts // [] | length' "$SCENARIO")
  [ "$assert_count" -gt 0 ] || return 0

  local i field value
  for i in $(seq 0 $((assert_count - 1))); do
    # type becomes a host path component (log name, script path) before it is resolved.
    local atype_check
    atype_check=$(yq ".asserts[$i].type // \"\"" "$SCENARIO")
    if ! [[ "$atype_check" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
      echo "ERROR: asserts[$i].type must match ^[a-z0-9][a-z0-9-]*\$ (got: $atype_check)" >&2
      return 1
    fi
    # shortcut: `path` is not blocklist-validated (legit query strings need & and ?);
    # safe because probes pass it as argv, not a shell string. Revisit if a host-side sink appears.
    for field in namespace selector release service port tls_host tls_secret gateway_host ingress_host; do
      value=$(yq ".asserts[$i].$field // \"\"" "$SCENARIO")
      _validate_assert_field "asserts[$i].$field" "$value"
    done
  done
}

validate_assert_fields
. "$SCRIPT_DIR/lib/product-namespace.sh"
PRODUCT_NS_LABELS=$(product_namespace_labels "$SCENARIO")

# ---- Cilium CNI config ----
CNI_PROVIDER=$(yq      '.cluster.cni.provider // ""'               "$SCENARIO")
CNI_VERSION=$(yq       '.cluster.cni.version // ""'                "$SCENARIO")
CNI_VALUES=$(yq        '.cluster.cni.values // ""'                 "$SCENARIO")
CNI_KPR=$(yq           '.cluster.cni.kube_proxy_replacement // ""' "$SCENARIO")
CTS_CNI="${CNI_PROVIDER:-}"
CTS_CNI_VERSION="${CNI_VERSION:-}"
CTS_CNI_VALUES=""
CTS_CNI_KPR="${CNI_KPR:-}"
[ "$CNI_PROVIDER" != "null" ] && [ -n "$CNI_PROVIDER" ] && CTS_CNI="$CNI_PROVIDER" || CTS_CNI=""
[ "$CNI_VERSION"  != "null" ] && [ -n "$CNI_VERSION" ]  && CTS_CNI_VERSION="$CNI_VERSION"   || CTS_CNI_VERSION=""
[ -n "$CNI_VALUES" ] && [ "$CNI_VALUES" != "null" ] && [ -n "$CNI_VALUES" ] && CTS_CNI_VALUES="$(resolve_path "$CNI_VALUES")" || CTS_CNI_VALUES=""
[ "$CNI_KPR"      != "null" ] && [ -n "$CNI_KPR" ]      && CTS_CNI_KPR="$CNI_KPR"           || CTS_CNI_KPR=""
# shortcut: https:// URLs only (no local files, so replay bundles need no copy), lift it when a local CRD set needs this.
CTS_CNI_PRE_MANIFESTS=$(yq '.cluster.cni.pre_manifests // [] | join(" ")' "$SCENARIO")
for _pre_manifest in $CTS_CNI_PRE_MANIFESTS; do
  case "$_pre_manifest" in
    https://*) ;;
    *) echo "ERROR: cluster.cni.pre_manifests entry must be an https:// URL: $_pre_manifest" >&2; exit 1 ;;
  esac
done
# Export Cilium CNI vars for cluster-up.sh
export CTS_CNI CTS_CNI_VERSION CTS_CNI_VALUES CTS_CNI_KPR CTS_CNI_PRE_MANIFESTS

scenario_context() {
  case "$PROVIDER" in
    kind) echo "kind-${CLUSTER_NAME}" ;;
    minikube) echo "${CLUSTER_NAME}" ;;
    k3d) echo "k3d-${CLUSTER_NAME}" ;;
    *) echo "" ;;
  esac
}

# ---- Cloud-native authored-only guard (VAL-CLOUDX-008) ----
# Cloud-native scenarios (gke, eks, aks) are authored only — they must NOT
# trigger any cluster operations, cloud CLI calls, or kubectl --context.
# Exit 0 from the MAIN script (not a subshell) with a skip message.
case "$PROVIDER" in
  gke|eks|aks)
    echo "==> Cloud-native provider '$PROVIDER' — authored only; skipping cluster operations." >&2
    echo "    This repo does not run cloud-native scenarios. Apply the scenario to your own" >&2
    echo "    $PROVIDER cluster following the primer instructions." >&2
    exit 0
    ;;
esac

KUBE_CONTEXT="${KUBE_CONTEXT:-$(scenario_context)}"
export KUBE_CONTEXT
export HELM_KUBECONTEXT="$KUBE_CONTEXT"
. "$SCRIPT_DIR/lib/product-lifecycle.sh"
load_product_lifecycle

kubectl_ctx() {
  kubectl --context "$KUBE_CONTEXT" "$@"
}

helm_ctx() {
  helm --kube-context "$KUBE_CONTEXT" "$@"
}

TS="$(date -u +%Y%m%d-%H%M%S)"
# Reports root: explicit env > project's chart-test/reports > engine root reports
if [ -n "${REPORTS_DIR:-}" ]; then
  _REPORTS_ROOT="$REPORTS_DIR"
elif [ -d "$PROJECT_DIR/chart-test" ]; then
  _REPORTS_ROOT="$PROJECT_DIR/chart-test/reports"
else
  _REPORTS_ROOT="$ROOT_DIR/reports"
fi
REPORT_DIR="$_REPORTS_ROOT/scenario-${SCEN_ID}-${TS}"
ARTIFACTS_DIR="$REPORT_DIR/artifacts"
LOG_DIR="$ARTIFACTS_DIR/logs"

# ---- Scenario id collision detection (VAL-ENGINE-029) ----
# Check if a scenario subdirectory with the same ID already exists under
# the same reports root (e.g., from a prior run into the same run-<id>/).
# If a collision is found, append a deterministic suffix rather than silently
# overwriting.
_collision_base="$_REPORTS_ROOT"
if [ -n "${RUN_ID:-}" ] && [ -d "$_REPORTS_ROOT/$RUN_ID" ]; then
  _collision_base="$_REPORTS_ROOT/$RUN_ID"
fi
# Exact shape scenario-<id>-<date>-<time>[-<n>]: a bare prefix glob also matches
# sibling ids such as <id>-k3d.
_existing=$(find "$_collision_base" -maxdepth 1 -type d -name "scenario-${SCEN_ID}-*" 2>/dev/null \
  | grep -E "/scenario-${SCEN_ID}-[0-9]{8}-[0-9]{6}(-[0-9]+)?\$" || true)
if [ -n "$_existing" ]; then
  # Count existing directories with this scenario ID
  _count=$(printf '%s\n' "$_existing" | grep -c . || echo 0)
  _suffix=$(( _count + 1 ))
  REPORT_DIR="$_collision_base/scenario-${SCEN_ID}-${TS}-${_suffix}"
  echo "WARN: scenario id collision — ${SCEN_ID} already has ${_count} result dir(s); using suffix -${_suffix}" >&2
  ARTIFACTS_DIR="$REPORT_DIR/artifacts"
  LOG_DIR="$ARTIFACTS_DIR/logs"
fi
mkdir -p "$LOG_DIR" "$ARTIFACTS_DIR/fixtures" "$ARTIFACTS_DIR/manifests"
# Helm repo state is invocation-scoped: scenario-declared repos land in the
# run's artifacts, never in the user's global config. Children (cluster-up.sh,
# apply-scenario.sh, install-cilium.sh) inherit it.
export HELM_REPOSITORY_CONFIG="$ARTIFACTS_DIR/.helm/repositories.yaml"
export HELM_REPOSITORY_CACHE="$ARTIFACTS_DIR/.helm/cache"
mkdir -p "$HELM_REPOSITORY_CACHE"
RESULT="$REPORT_DIR/result.yaml"
echo "==> Scenario:   $SCEN_ID"
echo "==> Report dir: $REPORT_DIR"

# Assertions read the scenario directly. Bind only product references, leaving
# controller namespaces, release names and the original source path intact.
if [[ -n ${CTS_PROFILE_NAMESPACE:-} ]]; then
  if [[ $PROVIDER != kind || $KUBE_CONTEXT != "kind-$CLUSTER_NAME" ||
        $KEEP_CLUSTER != 1 || $KEEP_ON_FAILURE != 1 ||
        ! $CTS_PROFILE_NAMESPACE =~ ^htm-[a-z0-9-]{1,24}-[1-9][0-9]{0,9}$ ]]; then
    echo "INFRA_ERROR: invalid profile runner context or namespace" >&2
    exit 2
  fi
  # A cluster-local host (<name>.<ns>.svc[.suffix]) names the product namespace, so it follows the remap.
  yq -o=json '.' "$SCENARIO" | jq --arg ns "$CTS_PROFILE_NAMESPACE" '
    .product.namespace as $old | .product.namespace = $ns |
    def rehost: split(".") | if length >= 3 and .[1] == $old and .[2] == "svc" then .[1] = $ns else . end | join(".");
    ((.asserts[]?, .cluster.preinstall[]?) | select(.namespace == $old)).namespace = $ns |
    (.asserts[]? | select((.service // "") | endswith("." + $old))).service |=
      (rtrimstr("." + $old) + "." + $ns) |
    (.asserts[]? | (.tls_host, .gateway_host) | select(type == "string")) |= rehost
  ' | yq -p=json -o=yaml '.' > "$REPORT_DIR/profile-scenario.yaml"
  SCENARIO="$REPORT_DIR/profile-scenario.yaml"
  PRODUCT_NS=$CTS_PROFILE_NAMESPACE
fi

# ---- Emit partial artifacts early so even crashed runs leave breadcrumbs ----
# scenario.yaml (verbatim copy of input — will be rewritten with bundle-relative paths below)
cp "$SCENARIO" "$ARTIFACTS_DIR/scenario.yaml"

# ---- Vendor chart into artifacts/chart/ (F1.4 bundle replay) ----
vendor_chart() {
  local chart_src="$1" dest="$2"
  mkdir -p "$dest"
  if [ -d "$chart_src" ]; then
    # Chart at the project root: the default reports dir is inside the chart,
    # so skip any top-level entry that contains this run's artifacts.
    # .helmignore is the only dotfile vendored (never .git/).
    local art chart_src_entry real
    art=$(cd "$ARTIFACTS_DIR" && pwd -P)
    for chart_src_entry in "$chart_src"/* "$chart_src"/.helmignore; do
      [ -e "$chart_src_entry" ] || continue
      if [ -d "$chart_src_entry" ]; then
        real=$(cd "$chart_src_entry" && pwd -P)
        case "$art/" in
          "$real"/*)
            echo "==> Chart vendoring skipped '$(basename "$chart_src_entry")/' (it contains this run's reports)"
            continue ;;
        esac
      fi
      cp -R "$chart_src_entry" "$dest/"
    done
    echo "==> Chart vendored to $dest/"
  elif [[ "$PRODUCT_CHART" == oci://* ]] || [[ "$PRODUCT_CHART" == *://* ]]; then
    # OCI/URL refs can't be vendored; write a pointer file
    echo "chart_ref: $PRODUCT_CHART" > "$ARTIFACTS_DIR/chart/CHART_REF.yaml"
    echo "==> Chart is remote (OCI/URL), wrote pointer to $ARTIFACTS_DIR/chart/CHART_REF.yaml"
  else
    echo "WARN: chart path '$chart_src' is not a directory, cannot vendor" >&2
  fi
}
vendor_chart "$(resolve_path "$PRODUCT_CHART")" "$ARTIFACTS_DIR/chart"
if [[ "$UPGRADE_CHART" == /* ]]; then
  if [[ -d "$UPGRADE_CHART" ]]; then
    vendor_chart "$UPGRADE_CHART" "$ARTIFACTS_DIR/upgrade-from"
    yq -i '.lifecycle.upgrade_from.chart = "./upgrade-from"' "$ARTIFACTS_DIR/scenario.yaml"
  else
    cp -f "$UPGRADE_CHART" "$ARTIFACTS_DIR/upgrade-from.tgz"
    yq -i '.lifecycle.upgrade_from.chart = "./upgrade-from.tgz"' "$ARTIFACTS_DIR/scenario.yaml"
  fi
fi

# ---- Copy fixtures into artifacts/fixtures/ (early, so rewrite can reference them) ----
copy_fixtures_early() {
  local preinstall_count
  preinstall_count=$(yq '.cluster.preinstall // [] | length' "$SCENARIO")
  if [ "$preinstall_count" -gt 0 ]; then
    local i item_kind manifest_path resolved
    for i in $(seq 0 $((preinstall_count - 1))); do
      item_kind=$(yq ".cluster.preinstall[$i].kind // \"helm\"" "$SCENARIO")
      if [[ -n "$EXPANDED_SCENARIO" ]]; then mkdir -p "$ARTIFACTS_DIR/fixtures/preinstall-$i"; fi
      if [ "$item_kind" = "raw_manifest" ]; then
        manifest_path=$(yq ".cluster.preinstall[$i].path" "$SCENARIO")
        case "$manifest_path" in http://*|https://*) continue ;; esac
        resolved=$(resolve_path "$manifest_path")
        if [ -f "$resolved" ]; then
          cp -f "$resolved" "$ARTIFACTS_DIR/fixtures/$(preinstall_fixture_name "$i" "$resolved")"
        fi
      fi
      if [ "$item_kind" = "helm" ] || [ "$item_kind" = "" ]; then
        local values_kind
        values_kind=$(yq ".cluster.preinstall[$i].values | type" "$SCENARIO" 2>/dev/null || echo "!!null")
        if [ "$values_kind" = "!!str" ]; then
          local vpath
          vpath=$(yq ".cluster.preinstall[$i].values" "$SCENARIO")
          local resolved_vpath
          resolved_vpath=$(resolve_path "$vpath")
          if [ -f "$resolved_vpath" ]; then
            cp -f "$resolved_vpath" "$ARTIFACTS_DIR/fixtures/$(preinstall_fixture_name "$i" "$resolved_vpath")"
          fi
        fi
      fi
    done
  fi

  # Copy product.values files under their bundle fixture names
  local _vi _vpath
  for _vi in "${!PRODUCT_VALUES_FILES[@]}"; do
    _vpath=$(resolve_path "${PRODUCT_VALUES_FILES[$_vi]}")
    if [ -f "$_vpath" ]; then
      cp -f "$_vpath" "$ARTIFACTS_DIR/fixtures/${PRODUCT_VALUES_FIXTURES[$_vi]}"
    fi
  done

  # Copy cluster.config if it's a local file
  local cluster_cfg
  cluster_cfg=$(yq '.cluster.config // ""' "$SCENARIO")
  if [ -n "$cluster_cfg" ] && [ "$cluster_cfg" != "null" ]; then
    local cfg_resolved
    cfg_resolved=$(resolve_path "$cluster_cfg")
    if [ -f "$cfg_resolved" ]; then
      cp -f "$cfg_resolved" "$ARTIFACTS_DIR/fixtures/$(basename "$cfg_resolved")"
    fi
  fi

  # Copy CNI values file if specified
  if [ -n "$CTS_CNI_VALUES" ] && [ -f "$CTS_CNI_VALUES" ]; then
    cp -f "$CTS_CNI_VALUES" "$ARTIFACTS_DIR/fixtures/$(basename "$CTS_CNI_VALUES")"
  fi
}
copy_fixtures_early

# ---- Rewrite artifacts/scenario.yaml with bundle-relative paths (F1.4 bundle replay) ----
rewrite_scenario_for_bundle() {
  local bundle_scenario="$ARTIFACTS_DIR/scenario.yaml"

  # Rewrite product.chart to ./chart (unless it's a remote ref)
  local chart_path="$PRODUCT_CHART"
  case "$chart_path" in
    oci://*|https://*|http://*) ;;  # Keep remote refs as-is
    *)
      yq -i '.product.chart = "./chart"' "$bundle_scenario"
      ;;
  esac

  # Rewrite product.values: list when source was list, string when string
  if [ "${#PRODUCT_VALUES_FILES[@]}" -gt 0 ]; then
    if [ "$(yq '.product.values | type' "$SCENARIO")" = "!!seq" ]; then
      local _vals_json
      _vals_json=$(printf '%s\n' "${PRODUCT_VALUES_FIXTURES[@]}" | jq -R '"./fixtures/" + .' | jq -sc .)
      _VALS_JSON="$_vals_json" yq -i '.product.values = env(_VALS_JSON)' "$bundle_scenario"
    else
      yq -i ".product.values = \"./fixtures/${PRODUCT_VALUES_FIXTURES[0]}\"" "$bundle_scenario"
    fi
  fi

  # Rewrite cluster.config if present
  local _cfg
  _cfg=$(yq '.cluster.config // ""' "$SCENARIO")
  if [ -n "$_cfg" ] && [ "$_cfg" != "null" ] && [ "$_cfg" != "" ]; then
    local cfg_basename
    cfg_basename=$(basename "$_cfg")
    yq -i ".cluster.config = \"./fixtures/$cfg_basename\"" "$bundle_scenario"
  fi

  # Rewrite preinstall paths
  local preinstall_count
  preinstall_count=$(yq '.cluster.preinstall // [] | length' "$SCENARIO")
  if [ "$preinstall_count" -gt 0 ]; then
    local i
    for i in $(seq 0 $((preinstall_count - 1))); do
      local item_kind
      item_kind=$(yq ".cluster.preinstall[$i].kind // \"helm\"" "$SCENARIO")

      # raw_manifest: rewrite path
      if [ "$item_kind" = "raw_manifest" ]; then
        local manifest_path
        manifest_path=$(yq ".cluster.preinstall[$i].path" "$SCENARIO")
        case "$manifest_path" in
          http://*|https://*) ;;  # Keep URLs as-is
          *)
            local mbasename
            mbasename=$(preinstall_fixture_name "$i" "$manifest_path")
            yq -i ".cluster.preinstall[$i].path = \"./fixtures/$mbasename\"" "$bundle_scenario"
            ;;
        esac
      fi

      # helm: rewrite values if it's a file path (string), not inline object
      if [ "$item_kind" = "helm" ] || [ "$item_kind" = "" ]; then
        local values_kind
        values_kind=$(yq ".cluster.preinstall[$i].values | type" "$SCENARIO" 2>/dev/null || echo "!!null")
        if [ "$values_kind" = "!!str" ]; then
          local vnode
          vnode=$(yq ".cluster.preinstall[$i].values" "$SCENARIO")
          if [ -n "$vnode" ] && [ "$vnode" != "null" ]; then
            local vbasename
            vbasename=$(preinstall_fixture_name "$i" "$vnode")
            yq -i ".cluster.preinstall[$i].values = \"./fixtures/$vbasename\"" "$bundle_scenario"
          fi
        fi
      fi
    done
  fi

  # Rewrite CNI values path if set
  if [ -n "$CTS_CNI_VALUES" ] && [ -f "$CTS_CNI_VALUES" ]; then
    local cni_values_basename
    cni_values_basename=$(basename "$CTS_CNI_VALUES")
    yq -i ".cluster.cni.values = \"./fixtures/$cni_values_basename\"" "$bundle_scenario"
  fi
}
rewrite_scenario_for_bundle
bundle_pack_assertions

# ---- Resolve preinstall versions from versions.yaml config ----
# Global associative arrays populated by _resolve_versions():
#   _RESOLVED_VERSIONS[release_name] = resolved version string
#   _RESOLVED_SOURCES[release_name]  = "scenario" | "versions-config"
declare -A _RESOLVED_VERSIONS=()
declare -A _RESOLVED_SOURCES=()

# _resolve_versions: for each helm preinstall item in the scenario, determine
# the resolved version and its source ("scenario" when the YAML specifies it
# explicitly, "versions-config" when it is looked up from the merged
# engine/defaults/versions.yaml + project chart-test/versions.yaml config).
# Results are stored in _RESOLVED_VERSIONS and _RESOLVED_SOURCES.
_resolve_versions() {
  local engine_defaults="$ENGINE_DIR/defaults/versions.yaml"
  local project_versions="$PROJECT_DIR/chart-test/versions.yaml"
  local merged_yaml=""

  # Build merged config YAML string (project wins over engine defaults)
  if command -v yq >/dev/null 2>&1 && [ -f "$engine_defaults" ]; then
    if [ -f "$project_versions" ]; then
      # shellcheck disable=SC2016  # single quotes intentional: $item is a yq variable, not shell
      merged_yaml=$(yq eval-all '. as $item ireduce ({}; . * $item)' \
        "$engine_defaults" "$project_versions" 2>/dev/null || \
        yq '.' "$engine_defaults" 2>/dev/null || echo "")
    else
      merged_yaml=$(yq '.' "$engine_defaults" 2>/dev/null || echo "")
    fi
  fi

  local preinstall_count
  preinstall_count=$(yq '.cluster.preinstall // [] | length' "$SCENARIO")
  [ "$preinstall_count" -gt 0 ] || return 0

  local i
  for i in $(seq 0 $((preinstall_count - 1))); do
    local item_kind
    item_kind=$(yq ".cluster.preinstall[$i].kind // \"helm\"" "$SCENARIO")
    [ "$item_kind" = "helm" ] || continue
    # The profile owns shared releases. A scenario pin applies to standalone
    # replay only and is not evidence of the version on the warm cluster.
    if [[ -n ${CTS_PROFILE_NAMESPACE:-} && $(yq ".cluster.preinstall[$i].namespace" "$SCENARIO") != "$PRODUCT_NS" ]]; then
      continue
    fi

    local release version
    release=$(yq ".cluster.preinstall[$i].release" "$SCENARIO")
    if [ -z "$release" ] || [ "$release" = "null" ]; then continue; fi

    version=$(yq ".cluster.preinstall[$i].version // \"\"" "$SCENARIO")

    if [ -n "$version" ] && [ "$version" != "null" ]; then
      # Scenario YAML specifies version explicitly — takes precedence
      _RESOLVED_VERSIONS["$release"]="$version"
      _RESOLVED_SOURCES["$release"]="scenario"
    elif [ -n "$merged_yaml" ]; then
      # Look up from merged versions config
      local config_version
      config_version=$(echo "$merged_yaml" | REL="$release" yq '.preinstalls.[strenv(REL)].version // ""' 2>/dev/null || echo "")
      if [ -n "$config_version" ] && [ "$config_version" != "null" ] && [ "$config_version" != "" ]; then
        _RESOLVED_VERSIONS["$release"]="$config_version"
        _RESOLVED_SOURCES["$release"]="versions-config"
      fi
    fi
  done
}
_resolve_versions || true

_resolve_intents() {
  local requested name reason gaps
  requested=$(yq -o=json -I0 '.product.intents // {}' "$SCENARIO")
  load_product_intents "$SCEN_ID" "$requested"
  [[ "$requested" != '{}' ]] || return 0
  gaps="$INTENT_GAPS"
  if [ "$gaps" != '[]' ]; then
    name=$(jq -r '.[0].intent' <<< "$gaps")
    reason=$(jq -r '.[0].reason' <<< "$gaps")
    # Keep the first reason for the CSV. Recommendations need every requested
    # gap, without the values from successful mappings.
    RESULT_GAPS="$gaps" RESULT_NOTE="intent '$name' unsupported by this chart: $reason" \
      _result_write "$RESULT" '
        .fail_msg = strenv(RESULT_NOTE) |
        .unsupported_intents = (strenv(RESULT_GAPS) | from_json) |
        (.fail_msg, .unsupported_intents[].intent, .unsupported_intents[].reason) style="double"
      ' "$RESULT"
    result_finalize "$RESULT" SKIP "$LOG_DIR"
    echo "==> SKIP: intent '$name' declared unsupported: $reason"
    exit 0
  fi

  # Replay has no values map. Store the resolved paths in its product.set
  # with the same precedence as the install command.
  RESOLVED_SET="$INTENT_OVERRIDES" yq -i '
    .product.set = ((strenv(RESOLVED_SET) | from_json) * (.product.set // {})) |
    del(.product.intents)
  ' "$ARTIFACTS_DIR/scenario.yaml"
}

# versions.json — capture tool versions (including resolved preinstall info)
write_versions_json() {
  local _helm="" _kubectl="" _kind="" _minikube="" _k8s_server=""
  _helm=$(helm version --short 2>/dev/null | head -1 || echo "unknown")
  _kubectl=$(kubectl version --client --short 2>/dev/null | head -1 || kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion // "unknown"' || echo "unknown")
  _kind=$(kind version -q 2>/dev/null || echo "unknown")
  _minikube=$(minikube version --short 2>/dev/null | head -1 || echo "unknown")
  _k8s_server="unknown"
  # Try to get server version if cluster is reachable
  _k8s_server=$(kubectl_ctx version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion // "unknown"' || echo "unknown")
  K8S_SERVER_LIVE="$_k8s_server"

  # Base versions object (tool versions)
  local base_json
  base_json=$(jq -n \
    --arg helm "$_helm" \
    --arg kubectl "$_kubectl" \
    --arg kind "$_kind" \
    --arg minikube "$_minikube" \
    --arg k8s_server "$_k8s_server" \
    '{helm: $helm, kubectl: $kubectl, kind: $kind, minikube: $minikube, k8s_server: $k8s_server}')

  # Add preinstall version entries with 'source' tracking
  # Each entry: { "release-name": { "version": "...", "source": "scenario"|"versions-config" } }
  local preinstalls_json="{}"
  if [ "${#_RESOLVED_VERSIONS[@]}" -gt 0 ]; then
    local name
    for name in "${!_RESOLVED_VERSIONS[@]}"; do
      local ver="${_RESOLVED_VERSIONS[$name]}"
      local src="${_RESOLVED_SOURCES[$name]:-versions-config}"
      preinstalls_json=$(printf '%s' "$preinstalls_json" | jq \
        --arg name "$name" \
        --arg version "$ver" \
        --arg source "$src" \
        '. + {($name): {version: $version, source: $source}}')
    done
  fi

  echo "$base_json" | jq --argjson preinstalls "$preinstalls_json" \
    '. + {preinstalls: $preinstalls}' \
    > "$ARTIFACTS_DIR/versions.json"
}

# Capture Gateway API CRD version as an extension key in versions.json.
# Detects installed CRDs from gateway.networking.k8s.io and merges a
# gateway_api_crds key into the existing versions.json (preserving other keys).
capture_gateway_crds_version() {
  local _gw_crds=""
  # Check if GatewayClass CRD exists (indicates Gateway API CRDs are installed)
  if kubectl_ctx get crd gatewayclasses.gateway.networking.k8s.io >/dev/null 2>&1; then
    # Try to extract the version from the CRD's stored generation or app label
    _gw_crds=$(kubectl_ctx get crd gatewayclasses.gateway.networking.k8s.io \
      -o jsonpath='{.metadata.labels.app\.kubernetes\.io/version}' 2>/dev/null || echo "")
    # Fallback: try annotations
    if [ -z "$_gw_crds" ]; then
      _gw_crds=$(kubectl_ctx get crd gatewayclasses.gateway.networking.k8s.io \
        -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}' 2>/dev/null || echo "")
    fi
    # Fallback: derive from the CRD apiVersion in its stored manifest
    if [ -z "$_gw_crds" ]; then
      local _api_ver
      _api_ver=$(kubectl_ctx get crd gatewayclasses.gateway.networking.k8s.io \
        -o jsonpath='{.spec.versions[0].name}' 2>/dev/null || echo "")
      _gw_crds="$_api_ver"
    fi
    [ -z "$_gw_crds" ] && _gw_crds="v1"
  fi
  if [ -n "$_gw_crds" ] && [ -f "$ARTIFACTS_DIR/versions.json" ]; then
    jq --arg val "$_gw_crds" '. + {gateway_api_crds: $val}' \
      "$ARTIFACTS_DIR/versions.json" > "$ARTIFACTS_DIR/versions.json.tmp" \
      && mv -f "$ARTIFACTS_DIR/versions.json.tmp" "$ARTIFACTS_DIR/versions.json"
  fi
}

. "$SCRIPT_DIR/lib/output-contract.sh"
. "$SCRIPT_DIR/lib/result-emit.sh"

# Start result.yaml as we go so a crashed run still leaves breadcrumbs.
result_init "$RESULT" "$SCEN_ID" "$(result_scenario_label "$SOURCE_SCENARIO" "$PROJECT_DIR")" \
  "$(result_project_label "$PROJECT_DIR")" "$PROVIDER"

fail() {
  local stage="$1" msg="$2"

  # If _interrupted is set (by cleanup_on_signal SIGINT trap), do NOT
  # overwrite the INTERRUPTED status already written by the signal handler.
  # This prevents set -e from racing the SIGINT trap and writing FAIL
  # when the user hit Ctrl+C (VAL-ENGINE-027).
  if [ "${_interrupted:-0}" = "0" ]; then
    result_mark_failed "$RESULT" "$stage" "$msg"
    echo ""; echo "FAIL ($stage): $msg" >&2
  fi

  # Write partial applied-overrides.yaml if helm merge happened
  write_applied_overrides || true

  # Failure/Interrupt path defaults to teardown. KEEP_ON_FAILURE=1 opts into keeping.
  if [ "$KEEP_ON_FAILURE" != "1" ]; then
    echo "==> Tearing down cluster after failure (KEEP_ON_FAILURE=$KEEP_ON_FAILURE)" >&2
    PROVIDER="$PROVIDER" CLUSTER_NAME="$CLUSTER_NAME" bash "$SCRIPT_DIR/cluster-down.sh" 2>/dev/null || true
  else
    echo "==> Keeping cluster after failure (KEEP_ON_FAILURE=1)" >&2
  fi

  exit 1
}

# ---- Generate applied-overrides.yaml (uniform shape) ----
# Shape: { helm_values: <merged-map>, raw_manifest_refs: [<seq of paths>] }
# helm_values = SINGLE merged map computed from:
#   Layer 1: chart defaults (helm show values)
#   Layer 2: product.values file(s) in order (if specified)
#   Layer 3: resolved intents, then explicit product.set overrides
#   Precedence: set > intents > values[N] > ... > values[0] > defaults
# raw_manifest_refs = sequence of paths from raw_manifest preinstall items
write_applied_overrides() {
  local ao="$ARTIFACTS_DIR/applied-overrides.yaml"

  # -- Compute merged helm_values via temp files --
  local _tmp_defaults _tmp_set
  _tmp_defaults=$(mktemp)
  _tmp_set=$(mktemp)

  # Layer 1: chart defaults from helm show values
  local chart_src
  chart_src=$(resolve_path "$PRODUCT_CHART")
  if [ -d "$chart_src" ] && command -v helm >/dev/null 2>&1; then
    helm show values "$chart_src" > "$_tmp_defaults" 2>/dev/null || echo "{}" > "$_tmp_defaults"
  else
    echo "{}" > "$_tmp_defaults"
  fi

  # Layer 2: product.values files (if specified), in order
  local _tmp_values_files=()
  if [ "${#PRODUCT_VALUES_FILES[@]}" -gt 0 ]; then
    for vfile in "${PRODUCT_VALUES_FILES[@]}"; do
      local vpath vtmp
      vpath=$(resolve_path "$vfile")
      vtmp=$(mktemp)
      if [ -f "$vpath" ]; then
        cat "$vpath" > "$vtmp"
      else
        echo "{}" > "$vtmp"
      fi
      _tmp_values_files+=("$vtmp")
    done
  fi

  # Layer 3: use the same resolved overrides as bundle replay.
  yq '.product.set // {}' "$ARTIFACTS_DIR/scenario.yaml" > "$_tmp_set"

  # Merge: set > values[N] > ... > values[0] > defaults (rightmost wins) using yq ireduce
  local merged
  # shellcheck disable=SC2016  # single quotes are intentional: $item is a yq variable, not a shell variable
  merged=$(yq eval-all '. as $item ireduce ({}; . * $item)' "$_tmp_defaults" "${_tmp_values_files[@]}" "$_tmp_set" 2>/dev/null || echo "{}")
  rm -f "$_tmp_defaults" "${_tmp_values_files[@]}" "$_tmp_set"

  # -- Write applied-overrides.yaml --
  {
    echo "helm_values:"
    if [ "$merged" = "{}" ]; then
      echo "  {}"
    else
      echo "$merged" | sed 's/^/  /'
    fi
    echo "raw_manifest_refs:"
    # Collect raw_manifest paths from preinstall
    local preinstall_count refs_written
    preinstall_count=$(yq '.cluster.preinstall // [] | length' "$SCENARIO")
    refs_written=0
    if [ "$preinstall_count" -gt 0 ]; then
      local i item_kind manifest_path
      for i in $(seq 0 $((preinstall_count - 1))); do
        item_kind=$(yq ".cluster.preinstall[$i].kind // \"helm\"" "$SCENARIO")
        if [ "$item_kind" = "raw_manifest" ]; then
          manifest_path=$(yq ".cluster.preinstall[$i].path" "$SCENARIO")
          echo "  - ${manifest_path}"
          refs_written=1
        fi
      done
    fi
    if [ "$refs_written" -eq 0 ]; then
      echo "  []"
    fi
  } > "$ao"
}

# ---- Dump manifests via kubectl get -o yaml ----
capture_manifests() {
  local out_dir="$ARTIFACTS_DIR/manifests"
  # Capture resources in the product namespace
  local ns="$PRODUCT_NS"
  # Deployments
  kubectl_ctx get deployments -n "$ns" -o yaml > "$out_dir/deployments.yaml" 2>/dev/null || true
  # Services
  kubectl_ctx get services -n "$ns" -o yaml > "$out_dir/services.yaml" 2>/dev/null || true
  # ConfigMaps
  kubectl_ctx get configmaps -n "$ns" -o yaml > "$out_dir/configmaps.yaml" 2>/dev/null || true
  # Secrets: names/types/metadata only — data and stringData are stripped
  # before the file is written (SEC-01). Fail-closed: on any error the file
  # is empty, never raw.
  if ! kubectl_ctx get secrets -n "$ns" -o yaml 2>/dev/null \
      | redact_secret_manifest > "$out_dir/secrets.yaml.tmp.$$" 2>/dev/null; then
    : > "$out_dir/secrets.yaml.tmp.$$"
  fi
  mv -f "$out_dir/secrets.yaml.tmp.$$" "$out_dir/secrets.yaml"
  # Ingresses
  kubectl_ctx get ingress -n "$ns" -o yaml > "$out_dir/ingress.yaml" 2>/dev/null || true
  # Helm releases
  helm_ctx list -n "$ns" -o yaml > "$out_dir/helm-releases.yaml" 2>/dev/null || true

  # Also capture preinstall namespaces
  local preinstall_count
  preinstall_count=$(yq '.cluster.preinstall // [] | length' "$SCENARIO")
  if [ "$preinstall_count" -gt 0 ]; then
    local i pns
    for i in $(seq 0 $((preinstall_count - 1))); do
      pns=$(yq ".cluster.preinstall[$i].namespace // \"\"" "$SCENARIO")
      if [ -n "$pns" ] && [ "$pns" != "null" ] && [ "$pns" != "$ns" ]; then
        mkdir -p "$out_dir/ns-$pns"
        kubectl_ctx get all -n "$pns" -o yaml > "$out_dir/ns-$pns/resources.yaml" 2>/dev/null || true
      fi
    done
  fi

  # Capture Gateway API resources (cluster-scoped + namespace-scoped) — VAL-GW-020
  if kubectl_ctx get crd gatewayclasses.gateway.networking.k8s.io >/dev/null 2>&1; then
    kubectl_ctx get gatewayclasses -o yaml > "$out_dir/gatewayclasses.yaml" 2>/dev/null || true
    kubectl_ctx get gateways -A -o yaml > "$out_dir/gateways.yaml" 2>/dev/null || true
    kubectl_ctx get httproutes -A -o yaml > "$out_dir/httproutes.yaml" 2>/dev/null || true
    kubectl_ctx get grpcroutes -A -o yaml > "$out_dir/grpcroutes.yaml" 2>/dev/null || true
    kubectl_ctx get backendtlspolicies -A -o yaml > "$out_dir/backendtlspolicies.yaml" 2>/dev/null || true
  fi

  # Capture Istio CRD resources (ServiceEntry, VirtualService, DestinationRule,
  # istio Gateway, Sidecar, AuthorizationPolicy, PeerAuthentication) when present
  if kubectl_ctx get crd serviceentries.networking.istio.io >/dev/null 2>&1; then
    kubectl_ctx get serviceentries -A -o yaml > "$out_dir/istio-serviceentries.yaml" 2>/dev/null || true
    kubectl_ctx get virtualservices -A -o yaml > "$out_dir/istio-virtualservices.yaml" 2>/dev/null || true
    kubectl_ctx get destinationrules -A -o yaml > "$out_dir/istio-destinationrules.yaml" 2>/dev/null || true
    kubectl_ctx get gateways.networking.istio.io -A -o yaml > "$out_dir/istio-gateways.yaml" 2>/dev/null || true
    kubectl_ctx get sidecars -A -o yaml > "$out_dir/istio-sidecars.yaml" 2>/dev/null || true
    kubectl_ctx get authorizationpolicies -A -o yaml > "$out_dir/istio-authorizationpolicies.yaml" 2>/dev/null || true
    kubectl_ctx get peerauthentications -A -o yaml > "$out_dir/istio-peerauthentications.yaml" 2>/dev/null || true
  fi

  # Remove empty/invalid YAML files
  for f in "$out_dir"/*.yaml "$out_dir"/**/*.yaml; do
    [ -f "$f" ] || continue
    if [ ! -s "$f" ] || ! yq '.' "$f" >/dev/null 2>&1; then
      rm -f "$f"
    fi
  done
}

# ---- SIGINT cleanup: tear down cluster and mark result as INTERRUPTED ----
cleanup_on_signal() {
  echo "" >&2
  echo "==> SIGINT/SIGTERM received — cleaning up" >&2

  # Set interrupt guard BEFORE writing status so fail() cannot overwrite it.
  # This prevents set -e from racing the SIGINT trap and writing FAIL
  # when the user hit Ctrl+C (VAL-ENGINE-027).
  _interrupted=1

  result_mark_interrupted "$RESULT"

  # Write partial artifacts on signal
  write_applied_overrides || true

  # Interrupt path defaults to teardown. KEEP_ON_FAILURE=1 opts into keeping.
  if [ "$KEEP_ON_FAILURE" != "1" ]; then
    echo "==> Tearing down cluster after interrupt (KEEP_ON_FAILURE=$KEEP_ON_FAILURE)" >&2
    PROVIDER="$PROVIDER" CLUSTER_NAME="$CLUSTER_NAME" bash "$SCRIPT_DIR/cluster-down.sh" 2>/dev/null || true
  else
    echo "==> Keeping cluster after interrupt (KEEP_ON_FAILURE=1)" >&2
  fi
  exit 1
}

# ---- 1. Bring up cluster ---------------------------------------------------
export CLUSTER_NAME PROVIDER
[ -n "$K8S_VER"  ] && [ "$K8S_VER"  != "null" ] && export K8S_VERSION="$K8S_VER"
# A scenario that installs MetalLB needs a Docker network that only this cluster uses (the MetalLB
# probe checks it). cluster-up.sh creates it and cluster-down.sh removes it.
unset CTS_KIND_EXCLUSIVE_NETWORK
if [ "$PROVIDER" = kind ] && [[ -z ${CTS_PROFILE_NAMESPACE:-} ]] \
   && [ "$(yq '[.cluster.preinstall[]? | select(.kind == "helm") | (.chart // "") | sub(".*/"; "")] | contains(["metallb"])' "$SCENARIO")" = true ]; then
  export CTS_KIND_EXCLUSIVE_NETWORK=1 KIND_EXPERIMENTAL_DOCKER_NETWORK="$CLUSTER_NAME"
fi
if [ -n "$KIND_CFG" ] && [ "$KIND_CFG" != "null" ]; then
  KIND_CONFIG="$(resolve_path "$KIND_CFG")"
  export KIND_CONFIG
fi

# ---- Pre-boot fixture path validation (VAL-ENGINE-025) ----
# Check ALL referenced fixture/manifest paths BEFORE any cluster operation.
# If any path is missing, emit an actionable error naming the scenario id,
# the preinstall index, and the missing path — then exit with no cluster created.
validate_fixture_paths() {
  local preinstall_count
  preinstall_count=$(yq '.cluster.preinstall // [] | length' "$SCENARIO")
  if [ "$preinstall_count" -gt 0 ]; then
    local i item_kind manifest_path resolved
    for i in $(seq 0 $((preinstall_count - 1))); do
      item_kind=$(yq ".cluster.preinstall[$i].kind // \"helm\"" "$SCENARIO")

      # raw_manifest: validate path field exists and resolves
      if [ "$item_kind" = "raw_manifest" ]; then
        manifest_path=$(yq ".cluster.preinstall[$i].path" "$SCENARIO")
        if [ -z "$manifest_path" ] || [ "$manifest_path" = "null" ]; then
          echo "ERROR: scenario '$SCEN_ID' preinstall[$i] (kind: raw_manifest) missing required 'path' field" >&2
          echo "       No cluster will be created." >&2
          exit 1
        fi
        case "$manifest_path" in http://*|https://*) continue ;; esac
        resolved=$(resolve_path "$manifest_path")
        if [ ! -f "$resolved" ]; then
          echo "ERROR: scenario '$SCEN_ID' preinstall[$i] (kind: raw_manifest) path not found: $resolved" >&2
          echo "       No cluster will be created. Fix the path and re-run." >&2
          exit 1
        fi
      fi

      # helm: validate values file path if it's a string reference
      if [ "$item_kind" = "helm" ] || [ "$item_kind" = "" ]; then
        local values_kind
        values_kind=$(yq ".cluster.preinstall[$i].values | type" "$SCENARIO" 2>/dev/null || echo "!!null")
        if [ "$values_kind" = "!!str" ]; then
          local vpath
          vpath=$(yq ".cluster.preinstall[$i].values" "$SCENARIO")
          local resolved_vpath
          resolved_vpath=$(resolve_path "$vpath")
          if [ ! -f "$resolved_vpath" ]; then
            echo "ERROR: scenario '$SCEN_ID' preinstall[$i] (kind: helm) values file not found: $resolved_vpath" >&2
            echo "       No cluster will be created. Fix the path and re-run." >&2
            exit 1
          fi
        fi
      fi
    done
  fi

  # Validate product values files
  if [ "${#PRODUCT_VALUES_FILES[@]}" -gt 0 ]; then
    for vfile in "${PRODUCT_VALUES_FILES[@]}"; do
      local vpath
      vpath=$(resolve_path "$vfile")
      if [ ! -f "$vpath" ]; then
        echo "ERROR: scenario '$SCEN_ID' product.values file not found: $vpath" >&2
        echo "       No cluster will be created. Fix the path and re-run." >&2
        exit 1
      fi
    done
  fi

  # Validate CNI values file if specified
  if [ -n "$CTS_CNI_VALUES" ] && [ ! -f "$CTS_CNI_VALUES" ]; then
    echo "ERROR: scenario '$SCEN_ID' cluster.cni.values file not found: $CTS_CNI_VALUES" >&2
    echo "       No cluster will be created. Fix the path and re-run." >&2
    exit 1
  fi
}
validate_fixture_paths
_resolve_intents

# Build the values arguments once. Let Helm merge defaults, ordered files,
# resolved intents and typed overrides identically for preflight and install.
PCHART="$(resolve_path "$PRODUCT_CHART")"
helm_args=()
for vfile in "${PRODUCT_VALUES_FILES[@]}"; do
  vpath="$(resolve_path "$vfile")"
  helm_args+=(-f "$vpath")
done
helm_args+=("${_INTENT_SET_ARGS[@]}")

# --set-json preserves escaped-dot paths, tabs, commas and YAML types.
set_count=$(yq '.product.set // {} | length' "$SCENARIO")
if [ "$set_count" -gt 0 ]; then
  while IFS= read -r _entry; do
    _k=$(jq -r '.key' <<<"$_entry")
    _vjson=$(jq -c '.value' <<<"$_entry")
    helm_args+=(--set-json "${_k}=${_vjson}")
  done < <(yq -o=json -I0 '.product.set // {} | to_entries | .[]' "$SCENARIO")
fi

# Render-based probes read product.set directly. Give them the same effective
# overrides as replay, without changing the input or duplicating Helm arguments.
if [[ -n "$EXPANDED_SCENARIO" && "$INTENT_OVERRIDES" != '{}' ]]; then
  EFFECTIVE_SET=$(yq -o=json -I0 '.product.set' "$ARTIFACTS_DIR/scenario.yaml") \
    yq -i '.product.set = (strenv(EFFECTIVE_SET) | from_json) | del(.product.intents)' "$SCENARIO"
fi

# Render once for drift. Only a local values schema makes this a blocking gate.
render_error=""
render_product_chart() {
  local stage=values-preflight msg="Helm could not check product values" diagnostic stderr_file
  local args=(template "$PRODUCT_RELEASE" "$PCHART" --namespace "$PRODUCT_NS")
  [[ -z "$UPGRADE_CHART" ]] || args+=(--is-upgrade)
  [[ -z "$K8S_VER" ]] || args+=(--kube-version "$K8S_VER")
  # Keep potentially sensitive manifests in memory, separate from diagnostics.
  stderr_file=$(mktemp)
  if rendered_product=$(helm "${args[@]}" "${helm_args[@]}" 2>"$stderr_file"); then
    rm -f "$stderr_file"
    return 0
  fi
  diagnostic=$(<"$stderr_file")
  rm -f "$stderr_file"
  rendered_product=""
  render_error=render-failed
  [[ -f "$PCHART/values.schema.json" ]] || return 0
  if grep -q "^Error: values don't meet the specifications of the schema" <<<"$diagnostic"; then
    stage=schema-mismatch
    msg="Product values failed validation against values.schema.json"
  elif grep -Eq '^Error: (execution error at |template: |chart requires kubeVersion:)' <<<"$diagnostic"; then
    # Helm checks the schema before rendering. A lookup or capability check
    # can require the real cluster, so leave that verdict to the install.
    echo "WARN: client-side render failed after values validation. Deferring rendering to Helm install." >&2
    return 0
  fi
  printf '%s\n' "$diagnostic" > "$LOG_DIR/$stage.log"
  msg="$msg. See $LOG_DIR/$stage.log"
  # fail() tears down clusters. This runner does not own one yet.
  result_mark_failed "$RESULT" "$stage" "$msg"
  echo "FAIL ($stage): $msg" >&2
  exit 1
}
render_product_chart

# Both context capture and the initial server version probe need kubectl.
# A profile run never switches the context, so it has none to restore.
ORIGINAL_KUBE_CONTEXT=""
# Default runs add nothing to the environment of repo and consumer children.
CTS_CHILD_ENV=()
if [[ -z ${CTS_PROFILE_NAMESPACE:-} ]]; then
  ORIGINAL_KUBE_CONTEXT="$(kubectl config current-context 2>/dev/null || echo "")"
fi
trap 'restore_original_context' EXIT
trap 'cleanup_on_signal' INT TERM
write_versions_json || true

if [[ -z ${CTS_PROFILE_NAMESPACE:-} ]]; then
  echo "==> Cluster up (provider=$PROVIDER cluster=$CLUSTER_NAME)"
  # Defer context restore to run-scenario.sh for the entire workflow.
  CTS_NO_CONTEXT_RESTORE=1 bash "$SCRIPT_DIR/cluster-up.sh" 2>&1 | tee "$LOG_DIR/cluster-up.log" \
    || fail cluster-up "see $LOG_DIR/cluster-up.log"
  # Pin all subsequent kubectl/helm operations to the scenario cluster context.
  kubectl config use-context "$KUBE_CONTEXT" >/dev/null 2>&1 \
    || fail cluster-up "unable to switch to kube context '$KUBE_CONTEXT'"
else
  echo "==> Using ready profile cluster $CLUSTER_NAME in namespace $PRODUCT_NS"
  # Parallel runs share one kubeconfig. use-context writes it under a lock and
  # fails when another run holds the lock, so profile runs never switch: every
  # call carries --context / --kube-context / KUBE_CONTEXT. Read-only check here.
  kubectl config get-contexts -o name "$KUBE_CONTEXT" >/dev/null 2>&1 \
    || fail cluster-up "unknown kube context '$KUBE_CONTEXT'"
  # The user's kubeconfig keeps its own current-context, so a bare kubectl or
  # helm in consumer code (asserts, preinstall) would hit that cluster. Those
  # children get a private copy with only this run's context, which is current.
  # The copy is a read of the shared file: no write lock. mktemp makes it 0600.
  # It lives under TMPDIR, not the report dir: artifacts are published and the
  # file holds cluster credentials.
  CTS_RUN_KUBECONFIG="$(mktemp "${TMPDIR:-/tmp}/htm-kubeconfig.XXXXXX")"
  chmod 600 "$CTS_RUN_KUBECONFIG"
  kubectl config view --minify --flatten --context "$KUBE_CONTEXT" > "$CTS_RUN_KUBECONFIG" 2>/dev/null \
    && [[ -s $CTS_RUN_KUBECONFIG ]] \
    || fail cluster-up "unable to write a private kubeconfig for kube context '$KUBE_CONTEXT'"
  CTS_CHILD_ENV=(env "KUBECONFIG=$CTS_RUN_KUBECONFIG")
fi

# Re-write versions.json now that cluster is up (k8s_server version available)
write_versions_json || true

# cluster-up.sh reuses an existing cluster whatever version it runs, so say so
# when that is not the version the scenario asked for. The verdict is unchanged.
_live_k8s="${K8S_SERVER_LIVE%%+*}"
if [ -n "$K8S_VER" ] && [ "$K8S_VER" != "null" ] \
   && [ -n "$_live_k8s" ] && [ "$_live_k8s" != "unknown" ] \
   && [ "$_live_k8s" != "$K8S_VER" ]; then
  echo "WARN: the scenario asks for Kubernetes ${K8S_VER}, but cluster '${CLUSTER_NAME}' runs ${_live_k8s}. An existing cluster is used as it is. This result is for ${_live_k8s}." >&2
fi

# ---- 2. Preinstall addons --------------------------------------------------
if [[ -n ${CTS_PROFILE_NAMESPACE:-} ]]; then
  . "$SCRIPT_DIR/lib/profile-scenario.sh"
  profile_create_namespace
  profile_preinstalls
fi
echo "==> Apply scenario preinstall"
PROJECT_DIR="$PROJECT_DIR" ${CTS_CHILD_ENV[@]+"${CTS_CHILD_ENV[@]}"} bash "$SCRIPT_DIR/apply-scenario.sh" --preinstall-only "$SCENARIO" 2>&1 \
  | tee "$LOG_DIR/preinstall.log" \
  || fail preinstall "see $LOG_DIR/preinstall.log"

# Capture Gateway API CRD version if preinstall installed them (VAL-GW-020)
capture_gateway_crds_version || true

# ---- 3. Install product chart ---------------------------------------------
echo "==> Install product chart: $PRODUCT_RELEASE ($PRODUCT_CHART)"
ensure_product_namespace "$PRODUCT_NS" "$PRODUCT_NS_LABELS" \
  || fail product-install "failed to prepare product namespace '$PRODUCT_NS'"

[ -e "$PCHART" ] || [[ "$PRODUCT_CHART" == oci://* ]] || [[ "$PRODUCT_CHART" == *://* ]] \
  || fail product-install "chart not found at $PCHART (and not an OCI/URL ref)"

HELM_TIMEOUT=$(yq '.cluster.helm_timeout // "5m"' "$SCENARIO")
install_stage=product-install
if [[ -n "$UPGRADE_CHART" ]]; then
  install_stage=upgrade
  helm_install_args=(upgrade "$PRODUCT_RELEASE" "$PCHART" --namespace "$PRODUCT_NS")
else
  helm_install_args=(upgrade --install "$PRODUCT_RELEASE" "$PCHART" --namespace "$PRODUCT_NS")
  # Do not let Helm recreate a labeled namespace without its policy.
  [ -n "$PRODUCT_NS_LABELS" ] || helm_install_args+=(--create-namespace)
fi
helm_install_args+=(--wait --timeout "$HELM_TIMEOUT")
if [ "${#PRODUCT_VALUES_FILES[@]}" -gt 0 ]; then
  for vfile in "${PRODUCT_VALUES_FILES[@]}"; do
    vpath="$(resolve_path "$vfile")"
    [ -f "$vpath" ] || fail product-install "product values file missing: $vpath"
  done
fi

# Best-effort: save pod/event listings and echo one cause line (reason strings
# only, never the free-text message; no describe/spec dumps, they print env values).
product_install_cause() {
  kubectl_ctx get pods -n "$PRODUCT_NS" -o wide --request-timeout=10s > "$LOG_DIR/product-pods.txt" 2>&1 || true
  kubectl_ctx get events -n "$PRODUCT_NS" --sort-by=.lastTimestamp --request-timeout=10s > "$LOG_DIR/product-events.txt" 2>&1 || true
  kubectl_ctx get pods -n "$PRODUCT_NS" -o json --request-timeout=10s 2>/dev/null | jq -r '
    ([.items[] | .metadata.name as $p
      | ((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]
      | select((.state.waiting.reason // "") != "")
      | {s: (.state.waiting.reason | IN("ContainerCreating", "PodInitializing")),
         t: "pod \($p) container \(.name) is waiting: \(.state.waiting.reason)"}]
      | sort_by(.s) | .[0].t)
    // ([.items[] | .metadata.name as $p
      | .status.conditions[]? | select(.type == "PodScheduled" and .status == "False")
      | "pod \($p) is not scheduled: \(.reason // "unknown")"][0])
    // empty' 2>/dev/null | head -1 || true
}

if [[ -n "$UPGRADE_CHART" ]]; then
  install_upgrade_source 2>&1 | tee "$LOG_DIR/upgrade-from.log" \
    || fail upgrade-from "helm install failed. See $LOG_DIR/upgrade-from.log"
fi
if ! helm_ctx "${helm_install_args[@]}" "${helm_args[@]}" 2>&1 | tee "$LOG_DIR/product-install.log"; then
  install_msg="helm install failed; see $LOG_DIR/product-install.log"
  [[ "$install_stage" != upgrade ]] || install_msg="helm upgrade failed. See $LOG_DIR/product-install.log"
  install_cause="$(product_install_cause || true)"
  [ -z "$install_cause" ] || install_msg="$install_msg (cause: $install_cause; events: $LOG_DIR/product-events.txt)"
  fail "$install_stage" "$install_msg"
fi

# Take the snapshot before assertions can mutate the release. Drift is evidence,
# independent of the scenario verdict.
capture_render_drift "$PRODUCT_NS" "$ARTIFACTS_DIR/render-drift.yaml" "$render_error" <<< "$rendered_product" \
  || echo "WARN: could not write render-drift.yaml" >&2
unset rendered_product

# ---- 4. Run asserts --------------------------------------------------------
emit_assert() {
  # $1=type $2=status $3=notes [$4=depth_level] [$5=detail] [$6=name]
  result_emit_assert "$RESULT" "$@" "${ASSERTION_PACKS[$i]:-}" || fail assert "Cannot record assertion '$1'"
}

acount=$(yq '.asserts | length' "$SCENARIO")
overall=PASS
run_assertions() {
  local phase="$1"
  echo "==> Running $acount assert(s)${phase:+ after $phase}"
  for i in $(seq 0 $((acount - 1))); do
    atype=$(yq ".asserts[$i].type" "$SCENARIO")
    aname=$(yq ".asserts[$i].name // \"\"" "$SCENARIO")
    asrc=$(yq ".asserts[$i].source // \"\"" "$SCENARIO")

    # Validate assert name if present (must match ^[a-z0-9][a-z0-9_-]{0,62}$)
    if [ -n "$aname" ] && ! [[ $aname =~ ^[a-z0-9][a-z0-9_-]{0,62}$ ]]; then
      echo "ERROR: Invalid assert name '$aname' at index $i — must match ^[a-z0-9][a-z0-9_-]{0,62}$"
      registry_depth=$(lookup_depth "$atype")
      depth="${registry_depth/dynamic/}" # never record "dynamic": no script ran, depth unknown
      emit_assert "$atype" FAIL "Invalid assert name '$aname' — must start with a-z0-9, then a-z0-9_- up to 63 chars total. No paths or special chars allowed." "$depth" "" ""
      overall=FAIL
      continue
    fi

    # Build label for log filename and export (name takes precedence over type)
    label="${aname:-$atype}"
    alog="$LOG_DIR/${phase:+$phase-}assert-$i-$label.log"
    echo ""
    echo "==> assert[$i] type=$atype${aname:+ name=$aname}"

    # ── Resolve depth_level from the registry before dispatch ─────────
    registry_depth=$(lookup_depth "$atype")
    depth="${registry_depth/dynamic/}" # early FAIL emits: "dynamic" is never recorded

    # ── Consumer-first assert resolution (Area E, architecture §3.E.1) ─
    # Single source of truth: resolve_assert_script() in output-contract.sh.
    # Prefer $PROJECT_DIR/chart-test/asserts/<type>.sh when present AND
    # executable; otherwise fall back to the engine assert.
    resolved_line=$(resolve_assert_script "$atype" "${PROJECT_DIR:-}/chart-test/asserts" "$ASSERTS_DIR")
    resolved=""

    case "$resolved_line" in
      RESOLVED:*)
        resolved="${resolved_line#RESOLVED:}"
        ;;
      FAIL:*)
        # No runnable script — consumer non-executable (VAL-PLUGGABLE-006)
        # or engine assert missing.
        emit_assert "$atype" FAIL "${resolved_line#FAIL:}" "$depth" "" "$aname"
        overall=FAIL
        continue
        ;;
    esac

    # Export everything an assert might need (VAL-PLUGGABLE-007).
    export RELEASE="$PRODUCT_RELEASE"
    export NAMESPACE="$PRODUCT_NS"
    export PROJECT_DIR
    export ASSERT_INDEX="$i"
    export ASSERT_NAME="$label"
    export REPORT_DIR ARTIFACTS_DIR
    export SCENARIO

    set +e
    PROJECT_DIR="$PROJECT_DIR" ${CTS_CHILD_ENV[@]+"${CTS_CHILD_ENV[@]}"} bash "$resolved" "$SCENARIO" "$i" \
         > "$alog" 2>&1
    _assert_ec=$?
    set -e

    # ── Parse structured output contract, with exit-code fallback ─────
    # Consumer assert exit-code contract preserved (VAL-PLUGGABLE-008):
    # exit 0 → PASS, non-zero → FAIL (unless overridden by ASSERTION_RESULT).
    parse_assert_log "$alog" "$_assert_ec"

    # ── Capture notes (PASS → tail 20, FAIL/SKIP → tail 40) ───────────
    notes="$(tail -n 20 "$alog" | sed 's/[[:cntrl:]]//g')"
    [ "$_PARSED_RESULT" != "PASS" ] && notes="$(tail -n 40 "$alog" | sed 's/[[:cntrl:]]//g')"

    # Registry depth is a ceiling; the assert may report less (ASSERTION_DEPTH).
    depth=$(resolve_effective_depth "$registry_depth" "${_PARSED_DEPTH:-}" "$asrc")
    if [ -n "$_PARSED_DEPTH" ] && [ "$depth" != "$_PARSED_DEPTH" ]; then
      notes="assert claimed depth ${_PARSED_DEPTH} above registry ceiling ${registry_depth}; recorded ${depth}"$'\n'"$notes"
    fi

    notes="${phase:+[$phase] }$notes"
    emit_assert "$atype" "$_PARSED_RESULT" "$notes" "$depth" "${_PARSED_DETAIL:-}" "$aname"

    # SKIP is non-failing (VAL-CROSS-003): only FAIL flips overall.
    if [ "$_PARSED_RESULT" = "FAIL" ]; then
      overall=FAIL
    fi
  done
}

run_assertions ""
if [[ "$overall" == PASS && "$IDEMPOTENCY" == true ]]; then
  check_product_idempotency "${helm_install_args[@]}" "${helm_args[@]}" 2>&1 | tee "$LOG_DIR/idempotency.log" \
    || fail idempotency "Helm reapply or manifest comparison failed. See $LOG_DIR/idempotency.log"
  run_assertions idempotency
fi
if [[ "$overall" == PASS && "$ROLLBACK" == true ]]; then
  helm_ctx rollback "$PRODUCT_RELEASE" 1 --namespace "$PRODUCT_NS" --wait --timeout "$HELM_TIMEOUT" \
    2>&1 | tee "$LOG_DIR/rollback.log" || fail rollback "Helm rollback failed. See $LOG_DIR/rollback.log"
  run_assertions rollback
fi

# ---- 5. Capture artifacts --------------------------------------------------
echo "==> Capturing artifacts"

# applied-overrides.yaml (uniform shape — merged helm_values map)
write_applied_overrides

# Manifests (kubectl get -o yaml dumps)
capture_manifests

# ---- 6. Wrap result --------------------------------------------------------
if [[ -n ${CTS_PROFILE_NAMESPACE:-} ]]; then
  # A stuck namespace is an infrastructure failure. Never publish PASS first.
  trap 'restore_original_context' EXIT
  profile_delete_namespace
fi
result_finalize "$RESULT" "$overall" "$LOG_DIR"

# ---- 7. Teardown (if KEEP_CLUSTER=0, unless KEEP_ON_FAILURE=1 and the run failed) ----
if [ "$KEEP_CLUSTER" = "0" ] && { [ "$overall" = "PASS" ] || [ "$KEEP_ON_FAILURE" != "1" ]; }; then
  echo "==> Tearing down cluster (KEEP_CLUSTER=0)"
  PROVIDER="$PROVIDER" CLUSTER_NAME="$CLUSTER_NAME" bash "$SCRIPT_DIR/cluster-down.sh" || true
elif [ "$KEEP_CLUSTER" = "0" ]; then
  echo "==> Keeping cluster after failure (KEEP_ON_FAILURE=1)"
else
  echo "==> Keeping cluster (KEEP_CLUSTER=$KEEP_CLUSTER)"
fi

echo ""
echo "==> $overall   ($RESULT)"
[ "$overall" = "PASS" ] || exit 1
