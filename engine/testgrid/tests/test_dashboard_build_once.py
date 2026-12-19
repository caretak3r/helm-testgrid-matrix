"""Tests for the dashboard build: each run is collected once, unchanged files are kept."""

from __future__ import annotations

import argparse
import os
from pathlib import Path

import pytest
import yaml

from testgrid import cli
from testgrid.collect import Run

RUN_IDS = ["run-a", "run-b", "run-c"]
OLD_MTIME = 1_000_000_000


def _result_yaml(status: str) -> str:
    return f"scenario_id: demo\nstatus: {status}\n"


def _make_run(reports: Path, run_id: str, status: str = "PASS") -> None:
    run_dir = reports / run_id
    scn_dir = run_dir / "scenario-demo"
    scn_dir.mkdir(parents=True)
    meta = {"run_id": run_id, "timestamp_utc": "2026-01-01T00:00:00Z", "num_agents": 1}
    (run_dir / "run-meta.yaml").write_text(yaml.dump(meta))
    (run_dir / "scenarios-snapshot.yaml").write_text("scenarios: []\n")
    (scn_dir / "result.yaml").write_text(_result_yaml(status))


def _reports(tmp_path: Path) -> Path:
    reports = tmp_path / "reports"
    for rid in RUN_IDS:
        _make_run(reports, rid)
    return reports


def _build(reports: Path, out: Path, run: str | None = None) -> int:
    ns = argparse.Namespace(reports=str(reports), out=str(out), run=run, scenarios=None)
    return cli.cmd_build(ns)


@pytest.fixture
def collect_calls(monkeypatch: pytest.MonkeyPatch) -> list[str]:
    calls: list[str] = []
    real = cli.collect_run

    def counting(reports_dir: Path, run_id: str) -> Run:
        calls.append(run_id)
        return real(reports_dir, run_id)

    monkeypatch.setattr(cli, "collect_run", counting)
    return calls


def test_collects_each_run_once_without_run_option(
    tmp_path: Path, collect_calls: list[str]
) -> None:
    assert _build(_reports(tmp_path), tmp_path / "out") == 0
    assert sorted(collect_calls) == RUN_IDS


def test_collects_each_run_once_with_run_option(tmp_path: Path, collect_calls: list[str]) -> None:
    out = tmp_path / "out"
    assert _build(_reports(tmp_path), out, run="run-b") == 0
    assert sorted(collect_calls) == RUN_IDS
    assert (out / "run-b" / "index.html").is_file()
    assert not (out / "run-a").exists()


def test_unchanged_files_are_not_rewritten(tmp_path: Path) -> None:
    reports, out = _reports(tmp_path), tmp_path / "out"
    _build(reports, out)
    files = [*out.rglob("*.html"), *out.rglob("run.json")]
    assert files
    for f in files:
        os.utime(f, (OLD_MTIME, OLD_MTIME))

    _build(reports, out)
    assert [f for f in files if f.stat().st_mtime != OLD_MTIME] == []

    (reports / "run-b" / "scenario-demo" / "result.yaml").write_text(_result_yaml("FAIL"))
    page = out / "run-b" / "index.html"
    before = page.read_text(encoding="utf-8")
    _build(reports, out)
    assert page.read_text(encoding="utf-8") != before
