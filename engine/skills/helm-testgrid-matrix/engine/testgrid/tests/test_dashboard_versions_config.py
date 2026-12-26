"""The Pages project pins Cilium separately from its Kubernetes version."""

import re
from pathlib import Path

import pytest

from testgrid import versions
from testgrid.cli import main
from testgrid.render import render_versions


def test_build_keeps_project_and_engine_versions_with_cilium(tmp_path: Path) -> None:
    chart = tmp_path / "chart-test"
    scenarios, reports, out = chart / "scenarios", chart / "reports", tmp_path / "dist"
    scenarios.mkdir(parents=True)
    reports.mkdir()
    (chart / "versions.yaml").write_text(
        'kubernetes:\n  kind: "v1.36.1"\n'
        'cni:\n  cilium:\n    chart: cilium\n    version: "1.19.4"\n    repo: https://helm.cilium.io\n'
    )
    args = ["build", "--reports", str(reports), "--scenarios", str(scenarios), "--out", str(out)]
    assert main(args) == 0
    html = (out / "versions.html").read_text()
    assert html.count('class="versions-table"') == 6
    for key, version in (("kind", "v1.36.1"), ("cilium", "1.19.4")):
        row = html.split(f'data-key="{key}"', 1)[1].split("</tr>", 1)[0]
        assert version in row and "project-override" in row
    assert "engine-default" in html.split('data-key="helm"', 1)[1].split("</tr>", 1)[0]
    assert "fetch('/api/version-edit'" in html
    assert "Update not saved" in html


def test_static_version_edits_are_disabled_with_an_explanation(tmp_path: Path) -> None:
    config = {"kubernetes": {"kind": "1.31"}, "cli_tools": {"helm": "3.17"}}
    html = render_versions(tmp_path, merged_config=config).read_text()
    edits = re.findall(r'<button\b[^>]*class="btn-edit-ver"[^>]*>Edit</button>', html)
    assert len(edits) == 2
    for button in edits:
        assert re.search(r"\sdisabled(?:\s|=|>)", button)
        assert 'aria-describedby="version-edit-hint"' in button
    hint = html.split('id="version-edit-hint"', 1)[1].split("</p>", 1)[0]
    assert "cannot save edits" in hint and "chart-test/versions.yaml" in hint and "rebuild" in hint


def test_static_tables_hide_actions_but_keep_edit_buttons(tmp_path: Path) -> None:
    config = {
        "kubernetes": {"kind": "1.31"},
        "cni": {"cilium": {"version": "1.19.4"}},
        "preinstalls": {
            "mesh": {"version": "1.2", "chart": "gateway", "repo": "https://example.org/charts"}
        },
    }
    html = render_versions(tmp_path, merged_config=config).read_text()
    intro, *tables = html.split('<table class="versions-table">')
    assert len(tables) == 3
    for table in tables:
        headers = re.findall(r"<th\b([^>]*)>(.*?)</th>", table)
        visible = [name for attrs, name in headers if not re.search(r"\shidden\b", attrs)]
        assert visible == ["Component", "Version", "Source"]
    cells = re.findall(r"<td\b([^>]*)>(.*?)</td>", html, re.DOTALL)
    edits = [attrs for attrs, body in cells if 'class="btn-edit-ver"' in body]
    assert len(edits) == 2
    assert all(re.search(r"\shidden\b", attrs) for attrs in edits)
    assert intro.count('id="version-edit-hint"') == 1
    assert intro.split('id="edit-result-panel"')[0].count("chart-test/versions.yaml") == 1
    assert "gateway" in html and 'href="https://example.org/charts"' in html


def test_versions_distinguishes_empty_sections_from_errors(tmp_path: Path) -> None:
    html = render_versions(tmp_path, merged_config={}).read_text()
    assert "No versions configured" in html
    assert "no component versions" in html and "rebuild" in html
    assert "<table" not in html and "All values" not in html


@pytest.mark.parametrize(
    ("overrides", "reason"),
    [
        ("kubernetes: [/home/private/broken", "invalid YAML"),
        ("kubernetes: {kind: 123}", "invalid version settings"),
        ("unknown: private", "invalid version settings"),
        ("cni: {cilium: 123}", "invalid version settings"),
    ],
)
def test_invalid_versions_warn_without_publishing_inputs(
    tmp_path: Path, caplog: pytest.LogCaptureFixture, overrides: str, reason: str
) -> None:
    chart = tmp_path / "chart-test"
    chart.mkdir()
    (chart / "versions.yaml").write_text(overrides)
    html = render_versions(tmp_path, project_dir=tmp_path).read_text()
    assert reason in caplog.text and reason in html
    assert "Versions unavailable" in html and "rebuild" in html
    assert "private" not in html and str(tmp_path) not in html and "<table" not in html


def test_missing_engine_defaults_gives_recovery_step(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    monkeypatch.setattr(versions, "DEFAULT_ENGINE_VERSIONS", tmp_path / "missing.yaml")
    html = render_versions(tmp_path).read_text()
    assert "could not read" in caplog.text and "could not read" in html
    assert "engine/defaults/versions.yaml" in html and "rebuild" in html
    assert str(tmp_path) not in html
