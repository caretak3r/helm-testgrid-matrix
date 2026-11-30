"""Edge cases of the artifact-authoritative verdict reader."""

from pathlib import Path

from helm_testgrid_matrix.commands.verdict import read_result_status, result_dirs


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
