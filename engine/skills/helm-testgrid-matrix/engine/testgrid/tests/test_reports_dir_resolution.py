"""A relative --reports-dir must reach the engine scripts as an absolute path, and a
project without a scenarios directory must not render the bundled sample catalog."""

from __future__ import annotations

import os
import subprocess
from pathlib import Path
from textwrap import dedent

import pytest
from typer.testing import CliRunner

from helm_testgrid_matrix.main import app

runner = CliRunner()

SCRIPTS_DIR = Path(__file__).resolve().parents[2] / "scripts"


def _stub(tmp_path: Path, name: str, body: str) -> dict[str, str]:
    stub = tmp_path / name
    stub.write_text("#!/usr/bin/env bash\n" + dedent(body))
    stub.chmod(0o755)
    env = os.environ.copy()
    env["PATH"] = f"{tmp_path}{os.pathsep}{env.get('PATH', '')}"
    env["CTS_ENGINE_SCRIPTS_DIR"] = str(tmp_path)
    return env


@pytest.fixture
def cwd(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    work = tmp_path / "work"
    work.mkdir()
    monkeypatch.chdir(work)
    return work


def _dashboard_reports(tmp_path: Path, reports_dir: str) -> str:
    env = _stub(tmp_path, "build-dashboard.sh", 'echo "REPORTS_DIR=$REPORTS_DIR"\n')
    result = runner.invoke(app, ["dashboard", "--reports-dir", reports_dir], env=env)
    assert result.exit_code == 0, result.output
    return next(
        line.split("=", 1)[1]
        for line in result.stdout.splitlines()
        if line.startswith("REPORTS_DIR=")
    )


def test_dashboard_relative_reports_dir_is_absolute(tmp_path: Path, cwd: Path) -> None:
    assert _dashboard_reports(tmp_path, "rel/path") == os.path.join(os.getcwd(), "rel/path")


def test_dashboard_absolute_reports_dir_unchanged(tmp_path: Path, cwd: Path) -> None:
    assert _dashboard_reports(tmp_path, "/tmp/my-reports") == "/tmp/my-reports"


def _run_reports(tmp_path: Path, reports_dir: str) -> str:
    project = tmp_path / "proj"
    (project / "chart-test" / "scenarios").mkdir(parents=True)
    scenario = project / "chart-test" / "scenarios" / "s.yaml"
    scenario.write_text(
        "id: s\ncluster:\n  provider: kind\nproduct:\n  chart: ./chart\n"
        "  release: r\n  namespace: n\nasserts: []\ntags: []\n"
    )
    env = _stub(tmp_path, "dispatch-swarm.sh", 'echo "REPORTS_DIR=$REPORTS_DIR"\n')
    result = runner.invoke(
        app,
        ["run", "-s", str(scenario), "--project-dir", str(project), "--reports-dir", reports_dir],
        env=env,
    )
    assert result.exit_code == 0, result.output
    return next(
        line.split("=", 1)[1]
        for line in result.stdout.splitlines()
        if line.startswith("REPORTS_DIR=")
    )


def test_run_relative_reports_dir_is_absolute(tmp_path: Path, cwd: Path) -> None:
    assert _run_reports(tmp_path, "rel/path") == os.path.join(os.getcwd(), "rel/path")


def test_run_absolute_reports_dir_unchanged(tmp_path: Path, cwd: Path) -> None:
    assert _run_reports(tmp_path, "/tmp/my-reports") == "/tmp/my-reports"


def _build(tmp_path: Path, project: Path) -> subprocess.CompletedProcess[str]:
    """Run the real build-dashboard.sh with a recording `uv` on PATH."""
    env = _stub(tmp_path, "uv", 'printf "ARG[%s]\\n" "$@"\n')
    env.pop("REPORTS_DIR", None)
    env.pop("SCENARIOS_DIR", None)
    env["PROJECT_DIR"] = str(project)
    return subprocess.run(
        ["bash", str(SCRIPTS_DIR / "build-dashboard.sh")],
        env=env, capture_output=True, text=True, check=False,
    )  # fmt: skip


def test_missing_project_scenarios_means_no_sample_catalog(tmp_path: Path) -> None:
    project = tmp_path / "proj"
    (project / "chart-test" / "reports").mkdir(parents=True)
    proc = _build(tmp_path, project)
    assert proc.returncode == 0, proc.stderr
    assert str(project / "chart-test" / "scenarios") in proc.stderr
    # testgrid has no bundled catalog to fall back to: no flag means no catalog.
    assert "ARG[--scenarios]" not in proc.stdout.split()


def test_existing_project_scenarios_passed_explicitly(tmp_path: Path) -> None:
    project = tmp_path / "proj"
    (project / "chart-test" / "reports").mkdir(parents=True)
    (project / "chart-test" / "scenarios").mkdir()
    proc = _build(tmp_path, project)
    assert proc.returncode == 0, proc.stderr
    assert f"ARG[{project / 'chart-test' / 'scenarios'}]" in proc.stdout.split()
    assert proc.stderr == ""
