"""The matrix compares recent runs without losing older scenario results."""

import re
from pathlib import Path

from testgrid.collect import Run, Scenario
from testgrid.render import render_support_matrix


def test_matrix_compares_runs_and_sorts_by_latest_failure(tmp_path: Path) -> None:
    catalog = tmp_path / "scenarios"
    for category, sid in [("alpha", "recovered"), ("alpha", "absent"), ("zulu", "broken")]:
        directory = catalog / category
        directory.mkdir(parents=True, exist_ok=True)
        (directory / f"{sid}.yaml").write_text(f"id: {sid}\ntier: live\nname: '<{sid}>'\n")
    older = Run(
        run_id="run-z",
        timestamp_utc="2026-06-02T02:00:00Z",
        scenarios=[Scenario(id="recovered", status="FAIL"), Scenario(id="broken", status="PASS")],
    )
    newer = Run(
        run_id="run-a",
        timestamp_utc="2026-06-02 06:00:00+00:00",
        scenarios=[Scenario(id="broken", status="FAIL"), Scenario(id="recovered", status="PASS")],
    )
    html = render_support_matrix(catalog, None, [newer, older], tmp_path).read_text()
    assert html.count("<table") == 1
    assert re.findall(r'data-run-id="([^"]+)"', html) == ["run-a", "run-z"]
    rows = html.split("<tbody>")[1].split("</tbody>")[0].split("</tr>")[:-1]
    assert len(rows) == 3
    assert 'data-scenario-id="broken"' in rows[0] and 'data-status="FAIL"' in rows[0]
    assert "&lt;broken&gt;" in rows[0] and "<broken>" not in html
    recovered = next(row for row in rows if 'data-scenario-id="recovered"' in row)
    assert 'data-status="PASS"' in recovered
    assert recovered.index("status-pass") < recovered.index("status-fail")
    for row in rows:
        assert row.count('scope="row"') == 1
        assert row.count("<td") == 3  # Latest, newer, older
        assert 'data-tier="live"' in row
    assert 'type="search"' in html and 'value="NOT RUN"' in html and 'value="FAIL"' in html


def test_latest_includes_results_before_visible_runs(tmp_path: Path) -> None:
    catalog = tmp_path / "scenarios"
    (catalog / "network").mkdir(parents=True)
    (catalog / "network/solo.yaml").write_text("id: solo\n")
    runs = [Run(run_id=f"run-{i}") for i in range(6)]
    runs[0].scenarios.append(Scenario(id="solo", status="FAIL"))
    html = render_support_matrix(catalog, None, runs, tmp_path).read_text()
    assert re.findall(r'data-run-id="([^"]+)"', html) == [f"run-{i}" for i in range(5, 0, -1)]
    row = html.split('data-scenario-id="solo"')[1].split("</tr>")[0]
    assert 'data-status="FAIL"' in row
    assert row.count("status-fail") == 1
    assert row.count("<td") == 6


def test_matrix_keeps_catalog_access_without_runs(tmp_path: Path) -> None:
    catalog = tmp_path / "scenarios"
    (catalog / "network").mkdir(parents=True)
    (catalog / "network/solo.yaml").write_text("id: solo\n")
    html = render_support_matrix(catalog, None, [], tmp_path).read_text()
    assert "No runs" in html and 'href="getting-started.html"' in html
    assert 'data-status="NOT RUN"' in html and 'href="catalog/network/solo.yaml"' in html
    assert 'data-run-id="' not in html
