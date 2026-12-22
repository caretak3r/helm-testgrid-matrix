"""Shared consumer-project resolution for commands that read or write chart-test/."""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path
from typing import Any, NoReturn

import jsonschema
import yaml

PROJECT_MARKER = "helm-testgrid-matrix.yaml"


def find_project_dir(explicit: str | None = None) -> Path | None:
    """Return the consumer project directory, or None when there is none.

    Order: *explicit* (``--project-dir``), the ``PROJECT_DIR`` env var, then the
    nearest directory at or above the current directory that holds
    ``helm-testgrid-matrix.yaml``.
    """
    if explicit:
        return Path(explicit).resolve()

    env_dir = os.environ.get("PROJECT_DIR")
    if env_dir:
        return Path(env_dir).resolve()

    cwd = Path.cwd().resolve()
    for candidate in (cwd, *cwd.parents):
        if (candidate / PROJECT_MARKER).is_file():
            return candidate
    return None


def resolve_project_dir(explicit: str | None = None) -> Path:
    """Like :func:`find_project_dir`, but exits with code 2 and an init hint when none is found."""
    found = find_project_dir(explicit)
    if found is not None:
        return found

    print(
        f"ERROR: no {PROJECT_MARKER} found in {Path.cwd().resolve()} or its parent directories. "
        "Run 'helm-testgrid-matrix init' in your chart project, or pass --project-dir.",
        file=sys.stderr,
    )
    raise SystemExit(2)


def _config_error(path: Path, message: str) -> NoReturn:
    print(f"ERROR: {path}: {message}", file=sys.stderr)
    raise SystemExit(2)


def project_config(project: Path) -> dict[str, Any]:
    """Read a legacy project or validate v2 before using any configured paths."""
    path = project / PROJECT_MARKER
    if not path.is_file():
        return {}
    try:
        data = yaml.safe_load(path.read_text()) or {}
    except (OSError, yaml.YAMLError):
        _config_error(path, "cannot read project YAML")
    if not isinstance(data, dict):
        _config_error(path, "expected a mapping")
    if type(data.get("schema_version", 1)) is not int:
        _config_error(path, "schema_version must be an integer")
    if data.get("schema_version", 1) == 1:
        # Legacy readers use only the name, primary scenario directory and suites.
        return {k: data[k] for k in ("project", "scenarios_dir", "suites") if k in data}

    schema = Path(__file__).resolve().parents[4] / "templates/project.schema.json"
    try:
        jsonschema.validate(data, json.loads(schema.read_text()))
    except jsonschema.ValidationError as exc:
        # Config values may contain credentials supplied by mistake.
        field = ".".join(map(str, exc.absolute_path)) or "project configuration"
        _config_error(path, f"invalid {field} ({exc.validator})")
    data.setdefault("scenarios_dir", "chart-test/scenarios")
    data.setdefault("values_map", "chart-test/values-map.yaml")
    for field in ("chart_dir", "scenarios_dir", "scenario_sources", "values_map"):
        if field in data:
            paths = data[field] if field == "scenario_sources" else [data[field]]
            if any(
                not (project / item).resolve().is_relative_to(project.resolve()) for item in paths
            ):
                _config_error(path, f"{field} escapes project directory")
    return data


def product_defaults(project_root: Path, config: dict[str, Any]) -> tuple[str, str]:
    """Return ``(chart, release)`` for the scenario ``product`` block.

    release = ``project.name`` from ``helm-testgrid-matrix.yaml`` when present;
    chart = v2 ``chart_dir``, otherwise infer from ``Chart.yaml``.
    Anything not found keeps the historical default (``./chart``, ``sample``).
    """
    chart, release = "./chart", "sample"
    if (project_root / "chart" / "Chart.yaml").is_file():
        chart = "./chart"
    elif (project_root / "Chart.yaml").is_file():
        chart = "."
    chart = config.get("chart_dir", chart)
    project = config.get("project")
    name = project.get("name") if isinstance(project, dict) else None
    if isinstance(name, str) and name:
        release = name
    return chart, release


def scenario_output_dir(project: Path, config: dict[str, Any]) -> Path:
    """Write only to the primary v2 directory. Keep legacy scaffold destinations."""
    if config.get("schema_version") == 2:
        return project / str(config["scenarios_dir"])
    return project / "chart-test/scenarios"


def scenario_dirs(project: Path, config: dict[str, Any] | None = None) -> list[Path]:
    """Read the primary directory and any checked-out sources in declaration order."""
    if config is None:
        config = project_config(project)
    primary = config.get("scenarios_dir", "chart-test/scenarios")
    return [(project / rel).resolve() for rel in [primary, *config.get("scenario_sources", [])]]


def catalog_dirs(explicit: str | None, project_dir: str | None) -> list[Path]:
    """An explicit directory or CTS_SCENARIOS_DIR replaces the whole catalog."""
    override = explicit or os.environ.get("CTS_SCENARIOS_DIR")
    return (
        [Path(override).resolve()] if override else scenario_dirs(resolve_project_dir(project_dir))
    )


def scenario_files(roots: list[Path], *, missing_code: int = 1) -> list[Path]:
    """Keep the original extension order and emit overlapping files only once."""
    for root in roots:
        if not root.is_dir():
            print(f"ERROR: scenarios directory not found: {root}", file=sys.stderr)
            raise SystemExit(missing_code)
    return list(
        dict.fromkeys(
            path
            for root in roots
            for pattern in ("*.yaml", "*.yml")
            for path in sorted(root.rglob(pattern))
            if path.is_file()
        )
    )
