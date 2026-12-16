"""``helm-testgrid-matrix check`` subcommand — BYO chart check workflow.

Run a chart + values + success.yaml check: compile scenario, run it, derive verdict.

Exit codes:
  0 — Every check PASS
  1 — Any check not PASS, or result.yaml missing/unparseable
  2 — Invalid input (detected before cluster work)
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from datetime import UTC, datetime
from pathlib import Path
from typing import Any, NoReturn

import yaml

from helm_testgrid_matrix.commands.fix_cmd import _resolve_engine_script
from helm_testgrid_matrix.commands.generate_author_cmd import _validate_against_schema
from helm_testgrid_matrix.commands.verdict import read_result_status, result_dirs


def _die(msg: str, code: int = 1) -> NoReturn:
    """Print *msg* to stderr and exit with *code*."""
    print(msg, file=sys.stderr)
    raise SystemExit(code)


def _validate_success_yaml(success_path: Path) -> dict[str, str]:
    """Validate success.yaml structure and return test name->script mappings.

    Exits with code 2 on validation error.
    """
    if not success_path.exists():
        _die(f"success.yaml: file not found: {success_path}", code=2)

    try:
        with success_path.open("r", encoding="utf-8") as f:
            data = yaml.safe_load(f)
    except Exception as e:
        _die(f"success.yaml: failed to parse: {e}", code=2)

    if not isinstance(data, dict):
        _die("success.yaml: root must be a mapping", code=2)

    if set(data.keys()) != {"success"}:
        _die("success.yaml: root must contain exactly 'success' key", code=2)

    success = data["success"]
    if not isinstance(success, dict):
        _die("success.yaml: 'success' must be a mapping", code=2)

    if set(success.keys()) != {"tests"}:
        _die("success.yaml: 'success' must contain exactly 'tests' key", code=2)

    tests = success["tests"]
    if not isinstance(tests, dict):
        _die("success.yaml: 'tests' must be a mapping", code=2)

    if not tests:
        _die("success.yaml: 'tests' must contain at least one entry", code=2)

    # Validate test names and script paths
    name_pattern = re.compile(r"^[a-z0-9][a-z0-9_-]{0,62}$")
    test_scripts: dict[str, str] = {}
    success_dir = success_path.parent

    for name, script in tests.items():
        if not isinstance(name, str):
            _die(f"success.yaml: test name must be string: {name!r}", code=2)

        if not isinstance(script, str):
            _die(f"success.yaml: test script must be string: {script!r}", code=2)

        if not name_pattern.match(name):
            _die(
                f"success.yaml: invalid test name "
                f"(must match ^[a-z0-9][a-z0-9_-]{{0,62}}$): {name}",
                code=2,
            )

        # Resolve script path relative to success.yaml directory
        script_path = Path(script)
        if not script_path.is_absolute():
            script_path = success_dir / script_path
        script_path = script_path.resolve()

        if not script_path.exists():
            _die(
                f"success.yaml: test script not found: {script} (resolved to {script_path})", code=2
            )

        if not script_path.is_file():
            _die(f"success.yaml: test script is not a file: {script_path}", code=2)

        if not os.access(script_path, os.X_OK):
            _die(f"success.yaml: test script is not executable: {script_path}", code=2)

        test_scripts[name] = str(script_path)

    return test_scripts


def _validate_chart(chart: str) -> tuple[str, str]:
    """Validate chart and return (chart_path, chart_name).

    For local charts: validate directory exists with Chart.yaml.
    For OCI charts: return as-is, extract name from path.

    Exits with code 2 on validation error.
    """
    if chart.startswith("oci://"):
        # OCI chart: extract name from last path segment
        chart_name = chart.split("/")[-1]
        # Remove tag if present
        if ":" in chart_name:
            chart_name = chart_name.split(":")[0]
        return chart, chart_name

    # Local chart
    chart_path = Path(chart).resolve()
    if not chart_path.exists():
        _die(f"chart: directory not found: {chart_path}", code=2)

    if not chart_path.is_dir():
        _die(f"chart: not a directory: {chart_path}", code=2)

    chart_yaml = chart_path / "Chart.yaml"
    if not chart_yaml.exists():
        _die(f"chart: Chart.yaml not found in {chart_path}", code=2)

    # Read chart name from Chart.yaml
    try:
        with chart_yaml.open("r", encoding="utf-8") as f:
            chart_data = yaml.safe_load(f)
        chart_name = chart_data.get("name")
        if not chart_name:
            _die(f"chart: 'name' field missing in {chart_yaml}", code=2)
    except Exception as e:
        _die(f"chart: failed to parse {chart_yaml}: {e}", code=2)

    return str(chart_path), str(chart_name)


def _slugify_release(chart_name: str) -> str:
    """Convert chart name to a valid release slug.

    Lowercase, non [a-z0-9-] → '-', trimmed.
    Keep cluster name ≤ 45 chars: helm-testgrid-matrix-byo-<slug>.
    """
    slug = chart_name.lower()
    # Replace non-alphanumeric except dash with dash
    slug = re.sub(r"[^a-z0-9-]", "-", slug)
    # Trim leading/trailing dashes
    slug = slug.strip("-")

    # Ensure cluster name stays ≤ 45 chars
    # helm-testgrid-matrix-byo- = 28 chars
    max_slug_len = 45 - 28
    if len(slug) > max_slug_len:
        slug = slug[:max_slug_len].rstrip("-")

    return slug


def _validate_release_name(release: str) -> None:
    """Validate release as a DNS-1123 label (≤ 53 chars).

    Exits with code 2 on validation error.
    """
    # DNS-1123 label: lowercase alphanumeric or '-', start/end with alphanumeric
    if len(release) > 53:
        _die(f"--release: name too long (max 53 chars): {release}", code=2)

    if not re.match(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", release):
        _die(f"--release: invalid DNS-1123 label: {release}", code=2)


def _validate_values_files(values_files: list[str]) -> list[str]:
    """Validate values files exist and return absolute paths.

    Exits with code 2 on validation error.
    """
    abs_paths = []
    for values_file in values_files:
        path = Path(values_file).resolve()
        if not path.exists():
            _die(f"values file not found: {values_file}", code=2)
        if not path.is_file():
            _die(f"values file is not a file: {values_file}", code=2)
        abs_paths.append(str(path))
    return abs_paths


def _validate_scenario(scenario_yaml: str) -> None:
    """Validate the compiled scenario against the schema; a failure is an internal error."""
    ok, error_msg = _validate_against_schema(scenario_yaml)
    if not ok:
        _die(f"Internal error: compiled scenario failed schema validation:\n{error_msg}", code=2)


def _build_scenario(
    chart: str,
    release: str,
    namespace: str,
    values_files: list[str],
    test_scripts: dict[str, str],
    k8s_version: str | None,
) -> dict[str, Any]:
    """Build the scenario dict."""
    scenario_id = f"byo-{release}"

    cluster: dict[str, Any] = {"provider": "kind"}
    if k8s_version:
        cluster["k8s_version"] = k8s_version

    product: dict[str, Any] = {
        "chart": chart,
        "release": release,
        "namespace": namespace,
    }
    if values_files:
        product["values"] = values_files

    asserts: list[dict[str, Any]] = [
        {"type": "helm-status-deployed", "release": release, "namespace": namespace},
        {"type": "pods-ready", "namespace": namespace},
    ]

    # Add smoke-script asserts for each test in order
    for name, script_path in test_scripts.items():
        asserts.append(
            {
                "type": "smoke-script",
                "name": name,
                "path": script_path,
            }
        )

    scenario: dict[str, Any] = {
        "id": scenario_id,
        "cluster": cluster,
        "product": product,
        "asserts": asserts,
        "tags": ["byo"],
    }

    return scenario


def _run_scenario(
    scenario_path: Path, success_dir: Path, run_dir: Path, slug: str, keep_cluster: bool
) -> None:
    """Run run-scenario.sh with the compiled scenario."""
    run_script = _resolve_engine_script("run-scenario.sh")

    env = os.environ.copy()
    env["PROJECT_DIR"] = str(success_dir)
    env["CLUSTER_NAME"] = f"helm-testgrid-matrix-byo-{slug}"
    env["KEEP_CLUSTER"] = "1" if keep_cluster else "0"
    env["REPORTS_DIR"] = str(run_dir)

    # Stream output to terminal; the exit code is never the verdict
    subprocess.run(["bash", str(run_script), str(scenario_path)], env=env)


def _print_results_table(run_dir: Path, scenario_id: str) -> bool:
    """Print one row per assert from this run's result.yaml; False if it is missing or invalid."""
    runs = result_dirs(run_dir, scenario_id)
    result_path = runs[-1] / "result.yaml" if runs else run_dir / "result.yaml"
    if not result_path.is_file():
        print(f"No result.yaml found under {run_dir}", file=sys.stderr)
        return False

    try:
        result_data = yaml.safe_load(result_path.read_text(encoding="utf-8"))
    except yaml.YAMLError as e:
        print(f"Failed to parse {result_path}: {e}", file=sys.stderr)
        return False
    asserts = result_data.get("asserts") if isinstance(result_data, dict) else None
    if not isinstance(asserts, list):
        stage = result_data.get("fail_stage") if isinstance(result_data, dict) else None
        if stage:
            print(f"No test ran. The run stopped at stage {stage}.", file=sys.stderr)
            if result_data.get("fail_msg"):
                print(str(result_data["fail_msg"]).strip(), file=sys.stderr)
            print(f"Full results: {result_path}", file=sys.stderr)
        else:
            print(f"No asserts list in {result_path}", file=sys.stderr)
        return False

    log_dir = Path(str(result_data.get("log_dir") or result_path.parent / "artifacts" / "logs"))
    print("\nTest Results:")
    print("-" * 80)
    for i, entry in enumerate(asserts):
        entry = entry if isinstance(entry, dict) else {}
        label = str(entry.get("name") or entry.get("type") or f"assert-{i}")
        status = str(entry.get("status", "UNKNOWN"))
        print(f"{label:40} | {status:10} | {log_dir / f'assert-{i}-{label}.log'}")
    print("-" * 80)
    print(f"\nFull results: {result_path}")
    return True


def check_cmd(
    chart: str,
    success: str,
    values: list[str] | None = None,
    release: str | None = None,
    namespace: str | None = None,
    k8s_version: str | None = None,
    keep_cluster: bool = False,
    reports_dir: str | None = None,
) -> None:
    """Execute the BYO chart check workflow.

    Args:
        chart: Local chart directory or oci:// ref
        success: Path to success.yaml
        values: List of values files (-f flags)
        release: Helm release name (default: chart name slug)
        namespace: Kubernetes namespace (default: release)
        k8s_version: Kubernetes version for kind cluster
        keep_cluster: Keep cluster after run
        reports_dir: Reports directory (default: reports/)
    """
    # 1. Validate inputs
    success_path = Path(success).resolve()
    test_scripts = _validate_success_yaml(success_path)
    success_dir = success_path.parent

    chart_path, chart_name = _validate_chart(chart)

    # Determine release name
    if release is None:
        release = _slugify_release(chart_name)
    _validate_release_name(release)

    slug = _slugify_release(release)

    # Determine namespace
    if namespace is None:
        namespace = release

    # Validate values files
    values_files = _validate_values_files(values or [])

    # 2. Compile and validate the scenario before touching the filesystem
    scenario = _build_scenario(
        chart=chart_path,
        release=release,
        namespace=namespace,
        values_files=values_files,
        test_scripts=test_scripts,
        k8s_version=k8s_version,
    )
    scenario_yaml = yaml.safe_dump(scenario, sort_keys=False, default_flow_style=False, width=200)
    _validate_scenario(scenario_yaml)

    # 3. Write it into a fresh run directory
    reports_root = Path(reports_dir).resolve() if reports_dir else Path.cwd() / "reports"
    timestamp = datetime.now(UTC).strftime("%Y%m%d-%H%M%S")
    run_dir = reports_root / f"byo-{release}-{timestamp}"
    run_dir.mkdir(parents=True, exist_ok=True)
    scenario_path = run_dir / "scenario.yaml"
    scenario_path.write_text(scenario_yaml, encoding="utf-8")

    # 4. Run scenario
    _run_scenario(scenario_path, success_dir, run_dir, slug, keep_cluster)

    # 5. Verdict from this run's result.yaml only; it must also parse for the table
    scenario_id = scenario["id"]
    status = read_result_status(run_dir, scenario_id)
    table_ok = _print_results_table(run_dir, scenario_id)
    if reports_root.is_relative_to(Path(chart_path).resolve()):
        print(
            f"NOTE: the reports are inside the chart directory ({reports_root}). "
            "'helm package' will include them. Pass --reports-dir with a path outside "
            "the chart, or add 'reports/' to .helmignore.",
            file=sys.stderr,
        )
    raise SystemExit(0 if status == "PASS" and table_ok else 1)
