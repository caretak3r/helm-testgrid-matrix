"""Edge cases of the artifact-authoritative verdict reader."""

from pathlib import Path

import pytest

from helm_testgrid_matrix.commands.verdict import (
    is_cloud_scenario,
    read_result_field,
    read_result_status,
    result_dirs,
)


def _run(root: Path, name: str, status: str) -> Path:
    d = root / name
    d.mkdir()
    (d / "result.yaml").write_text(f"scenario_id: x\nstatus: {status}\n")
    return d


def test_id_prefix_never_matches_a_longer_id(tmp_path: Path) -> None:
    _run(tmp_path, "scenario-minimal-20260101-000000", "FAIL")
    _run(tmp_path, "scenario-minimal-tls-20260101-000001", "PASS")
    assert read_result_status(tmp_path, "minimal") == "FAIL"


def test_stale_run_is_ignored(tmp_path: Path) -> None:
    old = _run(tmp_path, "scenario-a-20260101-000000", "PASS")
    assert read_result_status(tmp_path, "a", ignore={old}) is None


def test_collision_suffix_orders_numerically(tmp_path: Path) -> None:
    _run(tmp_path, "scenario-a-20260101-000000-10", "PASS")
    _run(tmp_path, "scenario-a-20260101-000000-9", "FAIL")
    assert [p.name for p in result_dirs(tmp_path, "a")][-1].endswith("-10")
    assert read_result_status(tmp_path, "a") == "PASS"


def test_read_result_uses_top_level_yaml_strings(tmp_path: Path) -> None:
    _run(tmp_path, "scenario-a-20260101-000000", '" FAIL " # verdict\nfail_stage: "cluster-up"')
    assert read_result_status(tmp_path, "a") == "FAIL"
    assert read_result_field(tmp_path, "a", "fail_stage") == "cluster-up"


@pytest.mark.parametrize(
    "contents",
    [
        "status: PASS\nasserts: [broken",
        "status: PASS\n---\nstatus: FAIL",
        'status: "  "',
        "status: [PASS]",
        "status: null",
        "asserts:\n  - status: PASS",
        "- status: PASS",
    ],
)
def test_unusable_result_never_returns_pass(tmp_path: Path, contents: str) -> None:
    _run(tmp_path, "scenario-a-20260101-000000", "PASS")
    newest = _run(tmp_path, "scenario-a-20260101-000001", "PASS")
    (newest / "result.yaml").write_text(contents, encoding="utf-8")
    assert read_result_status(tmp_path, "a") is None


@pytest.mark.parametrize(
    ("provider", "expected"),
    [
        ("gke", True),
        ("eks", True),
        ("aks", True),
        ("kind", False),
        ("k3d", False),
        ("vcluster", False),
    ],
)
def test_is_cloud_scenario_follows_the_provider_manifest(
    tmp_path: Path, provider: str, expected: bool
) -> None:
    scenario = tmp_path / "s.yaml"
    scenario.write_text(f"id: s\ncluster:\n  provider: {provider}\n")
    assert is_cloud_scenario(scenario) is expected
