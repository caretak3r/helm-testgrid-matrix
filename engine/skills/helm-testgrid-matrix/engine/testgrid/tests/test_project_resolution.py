"""`new`, `list variants` and `generate pick` must not fall back to the sample project."""

from __future__ import annotations

from pathlib import Path

import pytest
from typer.testing import CliRunner

from helm_testgrid_matrix.commands import dashboard_cmd
from helm_testgrid_matrix.commands.project_resolve import find_project_dir
from helm_testgrid_matrix.main import app

runner = CliRunner()

EXAMPLES = Path(__file__).resolve().parents[3] / "examples"

COMMANDS = {
    "new": ["new", "capability/labels"],
    "list": ["list", "variants"],
    "pick": [
        "generate",
        "pick",
        "--category",
        "certificates",
        "--integration",
        "cert-manager",
        "--variant",
        "self-signed",
    ],
}


def _tree(root: Path) -> set[tuple[str, float]]:
    return {(str(p), p.stat().st_mtime) for p in root.rglob("*")}


@pytest.fixture(autouse=True)
def _no_project_env(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("PROJECT_DIR", raising=False)
    monkeypatch.delenv("CTS_SCENARIOS_DIR", raising=False)


@pytest.mark.parametrize("args", COMMANDS.values(), ids=COMMANDS.keys())
def test_no_project_exits_2_and_leaves_examples_untouched(
    args: list[str], tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    empty = tmp_path / "empty"
    empty.mkdir()
    monkeypatch.chdir(empty)
    before = _tree(EXAMPLES)

    result = runner.invoke(app, args)

    assert result.exit_code == 2
    assert (
        f"ERROR: no helm-testgrid-matrix.yaml found in {empty.resolve()} or its parent "
        "directories. Run 'helm-testgrid-matrix init' in your chart project, "
        "or pass --project-dir."
    ) in result.output
    assert _tree(EXAMPLES) == before


def _make_project(root: Path) -> Path:
    scenarios = root / "chart-test" / "scenarios"
    scenarios.mkdir(parents=True)
    (root / "helm-testgrid-matrix.yaml").write_text("chart: .\n")
    (scenarios / "mine.yaml").write_text("id: mine\n")
    (root / "sub" / "dir").mkdir(parents=True)
    return root


def test_new_resolves_project_from_subdirectory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    project = _make_project(tmp_path / "proj")
    monkeypatch.chdir(project / "sub" / "dir")

    result = runner.invoke(app, COMMANDS["new"])

    assert result.exit_code == 0, result.output
    scenario = project / "chart-test" / "scenarios" / "capability" / "capability-labels.yaml"
    assert scenario.is_file()
    assert not (project / "sub" / "dir" / "chart-test").exists()


def test_list_resolves_project_from_subdirectory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    project = _make_project(tmp_path / "proj")
    monkeypatch.chdir(project / "sub" / "dir")

    result = runner.invoke(app, COMMANDS["list"])

    assert result.exit_code == 0, result.output
    assert str(project / "chart-test" / "scenarios" / "mine.yaml") in result.output


def test_pick_resolves_project_from_subdirectory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    project = _make_project(tmp_path / "proj")
    sample = EXAMPLES / "sample-product-chart" / "chart-test" / "scenarios" / "certificates"
    name = "certificates-cert-manager-self-signed-ca.yaml"
    (project / "chart-test" / "scenarios" / name).write_text((sample / name).read_text())
    monkeypatch.chdir(project / "sub" / "dir")

    result = runner.invoke(app, COMMANDS["pick"])

    assert result.exit_code == 0, result.output
    assert "cert-manager" in result.output


def test_list_and_pick_accept_project_dir_from_unrelated_directory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    project = _make_project(tmp_path / "proj")
    sample = EXAMPLES / "sample-product-chart" / "chart-test" / "scenarios" / "certificates"
    name = "certificates-cert-manager-self-signed-ca.yaml"
    (project / "chart-test" / "scenarios" / name).write_text((sample / name).read_text())
    elsewhere = tmp_path / "elsewhere"
    elsewhere.mkdir()
    monkeypatch.chdir(elsewhere)

    listed = runner.invoke(app, [*COMMANDS["list"], "--project-dir", str(project)])
    picked = runner.invoke(app, [*COMMANDS["pick"], "--project-dir", str(project)])

    assert listed.exit_code == 0, listed.output
    assert str(project / "chart-test" / "scenarios" / "mine.yaml") in listed.output
    assert picked.exit_code == 0, picked.output
    assert "cert-manager" in picked.output


def test_find_project_dir_none_outside_project(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.chdir(tmp_path)
    assert find_project_dir() is None


def test_find_project_dir_walks_up_from_subdirectory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    project = _make_project(tmp_path / "proj")
    monkeypatch.chdir(project / "sub" / "dir")
    assert find_project_dir() == project.resolve()
    assert find_project_dir(str(tmp_path)) == tmp_path.resolve()


@pytest.mark.parametrize("args", [["fix", "rec-abc123"], ["run", "--all"]], ids=["fix", "run"])
def test_fix_and_run_without_project_exit_2_with_init_hint(
    args: list[str], tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    empty = tmp_path / "empty"
    empty.mkdir()
    monkeypatch.chdir(empty)
    monkeypatch.setenv("CTS_LLM_CMD", "true")

    result = runner.invoke(app, args)

    assert result.exit_code == 2, result.output
    assert "helm-testgrid-matrix init" in result.output
    assert not list(tmp_path.rglob("run-*"))


def test_dashboard_reports_dir_follows_nearest_project(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("REPORTS_DIR", raising=False)
    project = _make_project(tmp_path / "proj")
    monkeypatch.chdir(project / "sub" / "dir")
    assert dashboard_cmd._resolve_reports_dir(None, None) == project / "chart-test" / "reports"

    monkeypatch.chdir(tmp_path)
    assert dashboard_cmd._resolve_reports_dir(None, None) == EXAMPLES.parent / "reports"
