"""Collector fallbacks: scenario-id parsing, status normalization."""

from __future__ import annotations

from pathlib import Path

import pytest
import yaml

from testgrid.collect import (
    _extract_scenario_id_from_dir,
    collect_run,
    load_scenario_results,
)


def _write_yaml(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(yaml.dump(data), encoding="utf-8")


@pytest.mark.parametrize(
    ("dir_name", "expected"),
    [
        ("scenario-minimal-20260603-114110", "minimal"),
        ("scenario-minimal-20260603-114110-5", "minimal"),
        ("scenario-ingress-contour-basic-20260602-235135-12", "ingress-contour-basic"),
        ("scenario-minimal", ""),
        ("scenario-minimal-notatimestamp", ""),
        ("run-minimal-20260603-114110", ""),
    ],
)
def test_extract_scenario_id_from_dir(dir_name: str, expected: str) -> None:
    """Old code rsplit the `-<n>` collision suffix into the timestamp and
    returned a bogus slice (e.g. `minimal-20260603`) instead of the id."""
    assert _extract_scenario_id_from_dir(dir_name) == expected


def _malformed_scenario_run(tmp_path: Path, status: str) -> Path:
    run_dir = tmp_path / "run-x"
    _write_yaml(run_dir / "result.yaml", {"scenarios": [{"id": "minimal", "status": status}]})
    bad = run_dir / "scenario-minimal-20260603-114110-5" / "result.yaml"
    bad.parent.mkdir(parents=True)
    bad.write_text("scenario_id: [unclosed\n  status: PASS: :\n", encoding="utf-8")
    return run_dir


def test_collision_suffixed_malformed_result_recovers_id(tmp_path: Path) -> None:
    """Keep the ID and artifact path, even when the summary says PASS."""
    run_dir = _malformed_scenario_run(tmp_path, "PASS")
    ((scenario, art_dir),) = load_scenario_results(run_dir)
    assert (scenario.id, scenario.status) == ("minimal", "UNKNOWN")
    assert scenario.fail_msg.startswith("result.yaml unparseable: ")
    assert str(art_dir.parent / "result.yaml") in scenario.fail_msg
    assert art_dir.parent.name == "scenario-minimal-20260603-114110-5"


def test_malformed_result_ignores_aggregate_status(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    """Do not even normalize a fallback status for a corrupt result."""
    run_dir = _malformed_scenario_run(tmp_path, "BOGUS")
    ((scenario, _),) = load_scenario_results(run_dir)
    assert (scenario.id, scenario.status) == ("minimal", "UNKNOWN")
    assert scenario.fail_msg.startswith("result.yaml unparseable: ")
    assert "BOGUS" not in capsys.readouterr().err


def test_malformed_result_without_summary(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    for name in ("scenario-probe-20260603-114110", "scenario-no-timestamp"):
        directory = tmp_path / name
        directory.mkdir()
        (directory / "result.yaml").write_text("asserts: [", encoding="utf-8")
    ((scenario, _),) = load_scenario_results(tmp_path)
    assert (scenario.id, scenario.status) == ("probe", "UNKNOWN")
    assert scenario.fail_msg.startswith("result.yaml unparseable: ")
    assert "skipping malformed" in capsys.readouterr().err


def test_top_level_fill_status_is_normalized(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    """Old code built the top-level fill-in Scenario with the raw `BOGUS`
    status, bypassing normalization."""
    run_dir = tmp_path / "run-x"
    _write_yaml(
        run_dir / "result.yaml", {"scenarios": [{"id": "only-aggregate", "status": "BOGUS"}]}
    )
    got = {s.id: s.status for s, _ in load_scenario_results(run_dir)}
    assert got == {"only-aggregate": "UNKNOWN"}
    assert "unknown status 'BOGUS'" in capsys.readouterr().err


def test_run_meta_list_values_join_in_the_run_header(tmp_path: Path) -> None:
    """Old code str()'d a list: the header showed `['k3d', 'kind']`."""
    reports = tmp_path / "reports"
    metas = {
        "run-mixed": {"cluster_provider": ["k3d", "kind"], "k8s_version": ["v1.29.0", "v1.30.0"]},
        "run-one": {"cluster_provider": "k3d", "k8s_version": "v1.29.0"},
    }
    for name, meta in metas.items():
        _write_yaml(reports / name / "run-meta.yaml", meta)
        _write_yaml(reports / name / "result.yaml", {"scenarios": [{"id": "a", "status": "PASS"}]})
    mixed = collect_run(reports, "run-mixed")
    assert (mixed.cluster_provider, mixed.k8s_version) == ("k3d, kind", "v1.29.0, v1.30.0")
    one = collect_run(reports, "run-one")
    assert (one.cluster_provider, one.k8s_version) == ("k3d", "v1.29.0")
