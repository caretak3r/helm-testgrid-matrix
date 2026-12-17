"""``helm-testgrid-matrix doctor`` runs verify.sh in tools-only mode and passes its rc through."""

from __future__ import annotations

from pathlib import Path

import pytest
from typer.testing import CliRunner

from helm_testgrid_matrix.main import app

runner = CliRunner()


def _invoke(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, exit_code: int):  # type: ignore[no-untyped-def]
    """Run ``doctor`` in an empty directory against a stub verify.sh."""
    scripts = tmp_path / "engine-stubs"
    scripts.mkdir()
    stub = scripts / "verify.sh"
    stub.write_text(
        "#!/usr/bin/env bash\n"
        'echo "stub verify tools_only=${VERIFY_TOOLS_ONLY:-unset}"\n'
        'echo "stub verify problem" >&2\n'
        f"exit {exit_code}\n"
    )
    stub.chmod(0o755)
    empty = tmp_path / "empty"
    empty.mkdir()
    monkeypatch.chdir(empty)
    monkeypatch.setenv("CTS_ENGINE_SCRIPTS_DIR", str(scripts))
    return runner.invoke(app, ["doctor"])


def test_doctor_exit_zero_in_empty_directory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    result = _invoke(tmp_path, monkeypatch, 0)
    assert result.exit_code == 0, result.output
    assert "stub verify tools_only=1" in result.output


def test_doctor_passes_exit_one_through(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    result = _invoke(tmp_path, monkeypatch, 1)
    assert result.exit_code == 1
    assert "stub verify tools_only=1" in result.output
    assert "stub verify problem" in result.output


def test_doctor_listed_in_help() -> None:
    result = runner.invoke(app, ["--help"])
    assert "doctor" in result.output
