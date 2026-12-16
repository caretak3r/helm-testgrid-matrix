"""``helm-testgrid-matrix test`` exit code and ``Open:`` count follow the final statuses."""

from __future__ import annotations

import re
from pathlib import Path
from textwrap import dedent

import pytest
from typer.testing import CliRunner

from helm_testgrid_matrix.main import app

from .test_cli_test import (
    _build_env,
    _setup_engine_stubs,
    _setup_llm_mock,
    _setup_stub_project,
    _write_stub,
)

runner = CliRunner()


def _invoke(tmp_path: Path, *, status: str | None, extra: list[str] | None = None) -> str:
    """Run ``test --no-fix`` on one scenario; return stdout (exit code checked by caller)."""
    scripts = _setup_engine_stubs(tmp_path, result_status=status)
    proj = _setup_stub_project(tmp_path, ["scenario-one.yaml"])
    result = runner.invoke(
        app,
        ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")]
        + (extra if extra is not None else ["--no-fix"]),
        env=_build_env(scripts, _setup_llm_mock(tmp_path)),
    )
    _invoke.exit_code = result.exit_code  # type: ignore[attr-defined]
    return result.stdout


def _open(stdout: str) -> int:
    m = re.search(r"Open:\s+(\d+)", stdout)
    assert m, stdout
    return int(m.group(1))


def test_all_pass_exits_zero(tmp_path: Path) -> None:
    out = _invoke(tmp_path, status="PASS")
    assert _invoke.exit_code == 0, out  # type: ignore[attr-defined]
    assert _open(out) == 0


def test_fail_no_fix_exits_one_and_counts_open(tmp_path: Path) -> None:
    out = _invoke(tmp_path, status="FAIL")
    assert _invoke.exit_code == 1, out  # type: ignore[attr-defined]
    assert _open(out) == 1


@pytest.mark.parametrize("status", ["INTERRUPTED", None, "BOGUS"])
def test_interrupted_missing_or_unknown_status_exits_one(
    tmp_path: Path, status: str | None
) -> None:
    out = _invoke(tmp_path, status=status)
    assert _invoke.exit_code == 1, out  # type: ignore[attr-defined]
    assert _open(out) == 1


def test_skip_is_clean(tmp_path: Path) -> None:
    out = _invoke(tmp_path, status="SKIP")
    assert _invoke.exit_code == 0, out  # type: ignore[attr-defined]


def test_expected_fail_scenario_is_exempt(tmp_path: Path) -> None:
    scripts = _setup_engine_stubs(tmp_path, result_status="FAIL")
    proj = _setup_stub_project(tmp_path, ["scenario-one.yaml"])
    scn = proj / "chart-test" / "scenarios" / "scenario-one.yaml"
    scn.write_text(scn.read_text().replace("tags: [suite-a, all]", "tags: [expected-fail]"))
    result = runner.invoke(
        app,
        ["test", "--project-dir", str(proj), "--no-fix", "--reports-dir", str(tmp_path / "r")],
        env=_build_env(scripts, _setup_llm_mock(tmp_path)),
    )
    assert result.exit_code == 0, result.stdout
    assert _open(result.stdout) == 0


def test_fail_then_pass_after_fix_exits_zero(tmp_path: Path) -> None:
    scripts = _setup_engine_stubs(tmp_path, result_status="AUTO")
    counter = tmp_path / "dispatch-count"
    _write_stub(
        scripts,
        "dispatch-swarm.sh",
        dedent(f"""\
            #!/usr/bin/env bash
            if [ -f "{counter}" ]; then exit 0; fi
            touch "{counter}"
            exit 1
        """),
    )
    proj = _setup_stub_project(tmp_path, ["scenario-one.yaml"])
    result = runner.invoke(
        app,
        ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
        env=_build_env(scripts, _setup_llm_mock(tmp_path)),
    )
    assert result.exit_code == 0, result.stdout
    assert _open(result.stdout) == 0
    assert re.search(r"Fixed:\s+1", result.stdout)
