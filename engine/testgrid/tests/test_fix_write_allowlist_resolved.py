"""The fix-loop write allowlist must judge the resolved target, not the raw path."""

from __future__ import annotations

from pathlib import Path

import pytest

from helm_testgrid_matrix.commands.fix_cmd import apply_llm_suggestion


@pytest.fixture
def chart_dir(tmp_path: Path) -> Path:
    chart = tmp_path / "chart"
    (chart / "templates").mkdir(parents=True)
    (chart / "chart-test" / "asserts").mkdir(parents=True)
    return chart


def _apply(chart: Path, rel: str) -> None:
    apply_llm_suggestion(chart, f"CHANGED FILE: {rel}\nkey: value")


def test_dotdot_into_denied_chart_test_dir_is_rejected(chart_dir: Path) -> None:
    with pytest.raises(ValueError, match="chart-test dir"):
        _apply(chart_dir, "templates/../chart-test/asserts/evil.bats")
    assert not (chart_dir / "chart-test" / "asserts" / "evil.bats").exists()


def test_dotdot_escaping_chart_root_is_rejected(chart_dir: Path) -> None:
    with pytest.raises(ValueError, match="escapes chart directory"):
        _apply(chart_dir, "templates/../../outside.yaml")
    assert not (chart_dir.parent / "outside.yaml").exists()


def test_symlink_component_pointing_outside_is_rejected(chart_dir: Path, tmp_path: Path) -> None:
    outside = tmp_path / "outside"
    outside.mkdir()
    (chart_dir / "templates" / "link").symlink_to(outside, target_is_directory=True)
    with pytest.raises(ValueError, match="escapes chart directory"):
        _apply(chart_dir, "templates/link/x.yaml")
    assert not (outside / "x.yaml").exists()


def test_symlink_component_into_denied_dir_is_rejected(chart_dir: Path) -> None:
    (chart_dir / "templates" / "link").symlink_to(
        chart_dir / "chart-test" / "asserts", target_is_directory=True
    )
    # The staged copy keeps the absolute link, which now leads out of the stage.
    with pytest.raises(ValueError, match="chart-test dir|escapes chart directory"):
        _apply(chart_dir, "templates/link/x.yaml")
    assert not (chart_dir / "chart-test" / "asserts" / "x.yaml").exists()


def test_plain_template_path_is_accepted(chart_dir: Path) -> None:
    _apply(chart_dir, "templates/deployment.yaml")
    assert (chart_dir / "templates" / "deployment.yaml").read_text() == "key: value\n"


def test_dotdot_resolving_inside_allowed_surface_lands_normalised(chart_dir: Path) -> None:
    (chart_dir / "templates" / "sub").mkdir()
    _apply(chart_dir, "templates/sub/../service.yaml")
    assert (chart_dir / "templates" / "service.yaml").read_text() == "key: value\n"
    assert not (chart_dir / "templates" / "sub" / "service.yaml").exists()
