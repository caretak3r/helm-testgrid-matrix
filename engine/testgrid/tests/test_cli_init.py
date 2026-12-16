"""Tests for ``helm-testgrid-matrix init``."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import yaml
from click.testing import Result
from typer.testing import CliRunner

from helm_testgrid_matrix.main import app

SCHEMA_PATH = Path(__file__).resolve().parents[3] / "engine" / "templates" / "scenario.schema.json"

runner = CliRunner()


def _chart(directory: Path, name: str = "my-app") -> None:
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "Chart.yaml").write_text(f"apiVersion: v2\nname: {name}\nversion: 0.1.0\n")


def _init(project: Path, *extra: str) -> Result:
    return runner.invoke(app, ["init", "--project-dir", str(project), *extra])


def _snapshot(project: Path) -> dict[str, bytes]:
    return {str(p): p.read_bytes() for p in sorted(project.rglob("*")) if p.is_file()}


def _scenario(project: Path) -> dict[str, Any]:
    loaded = yaml.safe_load((project / "chart-test/scenarios/minimal.yaml").read_text())
    assert isinstance(loaded, dict)
    return loaded


def test_chart_subdir_creates_skeleton(tmp_path: Path) -> None:
    _chart(tmp_path / "chart")
    result = _init(tmp_path)
    assert result.exit_code == 0, result.output
    for rel in (
        "helm-testgrid-matrix.yaml",
        "chart-test/scenarios/minimal.yaml",
        "chart-test/fixtures",
        "chart-test/assertions",
        "chart-test/.gitignore",
    ):
        assert (tmp_path / rel).exists(), rel
    assert (tmp_path / "chart-test/.gitignore").read_text() == "reports/\n"
    cfg = yaml.safe_load((tmp_path / "helm-testgrid-matrix.yaml").read_text())
    assert cfg["project"]["name"] == "my-app"
    assert set(cfg["suites"]) == {"pr-subset", "nightly-full", "customer-replica"}
    scenario = _scenario(tmp_path)
    assert scenario["product"]["chart"] == "chart"
    assert scenario["product"]["release"] == "my-app"
    assert "--suite pr-subset" in result.output


def test_chart_at_root(tmp_path: Path) -> None:
    _chart(tmp_path)
    assert _init(tmp_path).exit_code == 0
    assert _scenario(tmp_path)["product"]["chart"] == "."


def test_explicit_chart_path(tmp_path: Path) -> None:
    _chart(tmp_path / "deploy/helm")
    assert _init(tmp_path, "--chart", "deploy/helm").exit_code == 0
    assert _scenario(tmp_path)["product"]["chart"] == "deploy/helm"


def test_chart_named_after_its_folder_uses_project_dir_name(tmp_path: Path) -> None:
    project = tmp_path / "My_Shop"
    _chart(project / "chart", "chart")
    assert _init(project).exit_code == 0
    cfg = yaml.safe_load((project / "helm-testgrid-matrix.yaml").read_text())
    assert cfg["project"]["name"] == "my-shop"
    assert _scenario(project)["product"]["release"] == "my-shop"


def test_invalid_chart_name_becomes_dns_label(tmp_path: Path) -> None:
    _chart(tmp_path, "My_App.Chart")
    assert _init(tmp_path).exit_code == 0
    cfg = yaml.safe_load((tmp_path / "helm-testgrid-matrix.yaml").read_text())
    assert cfg["project"]["name"] == "my-app-chart"


def test_no_chart_fails_and_creates_nothing(tmp_path: Path) -> None:
    result = _init(tmp_path)
    assert result.exit_code == 2
    assert "ERROR: no Chart.yaml found at" in result.output
    assert "Pass --chart PATH." in result.output
    assert list(tmp_path.iterdir()) == []


def test_second_run_changes_nothing(tmp_path: Path) -> None:
    _chart(tmp_path / "chart")
    _init(tmp_path)
    before = _snapshot(tmp_path)
    result = _init(tmp_path)
    assert result.exit_code == 0
    assert "already initialized" in result.output
    assert _snapshot(tmp_path) == before


def test_existing_config_is_not_overwritten(tmp_path: Path) -> None:
    _chart(tmp_path / "chart")
    cfg = tmp_path / "helm-testgrid-matrix.yaml"
    cfg.write_bytes(b"schema_version: 1\n# custom\n")
    assert _init(tmp_path).exit_code == 0
    assert cfg.read_bytes() == b"schema_version: 1\n# custom\n"
    assert (tmp_path / "chart-test/scenarios/minimal.yaml").is_file()


def test_existing_scenario_skips_minimal(tmp_path: Path) -> None:
    _chart(tmp_path / "chart")
    scenarios = tmp_path / "chart-test/scenarios"
    scenarios.mkdir(parents=True)
    (scenarios / "mine.yml").write_text("id: mine\n")
    assert _init(tmp_path).exit_code == 0
    assert not (scenarios / "minimal.yaml").exists()
    assert (scenarios / "mine.yml").read_text() == "id: mine\n"


def test_generated_scenario_matches_schema(tmp_path: Path) -> None:
    _chart(tmp_path / "chart")
    _init(tmp_path)
    scenario = _scenario(tmp_path)
    assert scenario["id"] == "minimal"
    assert scenario["tags"] == ["pr-subset", "nightly"]
    assert scenario["asserts"] == [{"type": "pods-ready", "namespace": "my-app", "timeout": "5m"}]
    try:
        import jsonschema
    except ImportError:
        return
    jsonschema.validate(scenario, json.loads(SCHEMA_PATH.read_text()))


def test_next_step_names_test_command_with_project_dir(tmp_path: Path) -> None:
    _chart(tmp_path / "chart")

    result = _init(tmp_path)

    assert result.exit_code == 0, result.output
    assert (
        f"Next: helm-testgrid-matrix test --suite pr-subset --no-fix --project-dir {tmp_path}"
        in result.output
    )


def test_root_layout_creates_helmignore(tmp_path: Path) -> None:
    _chart(tmp_path)
    result = _init(tmp_path)
    assert result.exit_code == 0
    assert (tmp_path / ".helmignore").read_text() == "chart-test/\nhelm-testgrid-matrix.yaml\n"
    assert "created .helmignore" in result.output


def test_root_layout_appends_to_helmignore_without_trailing_newline(tmp_path: Path) -> None:
    _chart(tmp_path)
    (tmp_path / ".helmignore").write_text("*.swp\n.git")
    result = _init(tmp_path)
    assert result.exit_code == 0
    expected = "*.swp\n.git\nchart-test/\nhelm-testgrid-matrix.yaml\n"
    assert (tmp_path / ".helmignore").read_text() == expected
    assert "updated .helmignore" in result.output


def test_root_layout_adds_only_missing_helmignore_lines_once(tmp_path: Path) -> None:
    _chart(tmp_path)
    (tmp_path / ".helmignore").write_text("/chart-test/\n")
    assert _init(tmp_path).exit_code == 0
    first = (tmp_path / ".helmignore").read_bytes()
    assert first == b"/chart-test/\nhelm-testgrid-matrix.yaml\n"
    result = _init(tmp_path)
    assert (tmp_path / ".helmignore").read_bytes() == first
    assert ".helmignore" not in result.output


def test_chart_subdir_layout_never_touches_helmignore(tmp_path: Path) -> None:
    _chart(tmp_path / "chart")
    (tmp_path / "chart" / ".helmignore").write_text("*.swp\n")
    assert _init(tmp_path).exit_code == 0
    assert not (tmp_path / ".helmignore").exists()
    assert (tmp_path / "chart" / ".helmignore").read_text() == "*.swp\n"
    fresh = tmp_path / "other"
    _chart(fresh / "chart")
    assert _init(fresh).exit_code == 0
    assert not (fresh / ".helmignore").exists()
    assert not (fresh / "chart" / ".helmignore").exists()


def test_generated_files_have_comments_and_unchanged_content(tmp_path: Path) -> None:
    _chart(tmp_path / "chart")
    assert _init(tmp_path).exit_code == 0
    config_text = (tmp_path / "helm-testgrid-matrix.yaml").read_text()
    scenario_text = (tmp_path / "chart-test/scenarios/minimal.yaml").read_text()
    for text in (config_text, scenario_text):
        assert any(line.startswith("#") for line in text.splitlines())
    assert "docs/project-config.md" in config_text
    assert "docs/scenario-authoring.md" in scenario_text
    assert yaml.safe_load(config_text) == {
        "schema_version": 1,
        "project": {"name": "my-app"},
        "scenarios_dir": "chart-test/scenarios",
        "suites": {
            "pr-subset": {"tag_filter": ["pr-subset"], "max_minutes": 15},
            "nightly-full": {"tag_filter": ["nightly"]},
            "customer-replica": {"tag_filter": ["customer-replica"]},
        },
    }
    assert yaml.safe_load(scenario_text) == {
        "id": "minimal",
        "name": "Minimal install",
        "description": (
            "Baseline: the chart installs and its pods become ready on a stock kind cluster."
        ),
        "cluster": {"provider": "kind", "k8s_version": "v1.30.0"},
        "product": {"chart": "chart", "release": "my-app", "namespace": "my-app"},
        "asserts": [{"type": "pods-ready", "namespace": "my-app", "timeout": "5m"}],
        "tags": ["pr-subset", "nightly"],
    }
