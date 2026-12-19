"""Run history defaults to UTC start time and supports descending ID order."""

import re
from pathlib import Path

from testgrid.cli import main
from testgrid.collect import Run, Scenario
from testgrid.render import render_index, render_runs


def test_history_defaults_to_newest_with_undated_runs_last(tmp_path: Path) -> None:
    runs = [
        Run("run-y"),
        Run("run-b", "2026-06-02T08:00:00Z"),
        Run("run-z", "invalid"),
        Run("run-a", "2026-06-02T10:00:00+01:00"),
        Run("run-c", "2026-06-02T04:00:00-04:00"),
        Run("run-x"),
    ]
    html = render_runs(runs, tmp_path).read_text()
    assert re.findall(r'href="(run-.)/index.html"', html) == [
        "run-a",
        "run-c",
        "run-b",
        "run-z",
        "run-y",
        "run-x",
    ]
    assert html.count("Time unavailable") == 3
    sort = html.split('<select id="history-sort">')[1].split("</select>")[0]
    assert sort.strip().startswith('<option value="newest" selected>Newest first</option>')
    assert sort.count("selected") == 1
    assert '<option value="id">Run ID (Z–A)</option>' in sort
    for control, label in (("suite", "Suite"), ("status", "Status"), ("sort", "Sort by")):
        assert re.search(rf'<label for="history-{control}">{label}\s*<select', html)
        assert html.count(f'<select id="history-{control}">') == 1


def test_history_link_names_the_run_and_leaves_the_count_outside(tmp_path: Path) -> None:
    run = Run("run A&B", scenarios=[Scenario("ok", status="PASS")])
    html = render_runs([run], tmp_path).read_text()
    header = html.split('<th scope="row">', 1)[1].split("</th>", 1)[0]
    link = re.search(r'<a href="run%20A%26B/index\.html">(.*?)</a>', header, re.DOTALL)
    assert link is not None
    assert link.group(1).strip() == "run A&amp;B"
    assert "1 scenario" in header[link.end() :]


def test_history_marks_latest_and_latest_failure_independently(tmp_path: Path) -> None:
    runs = [
        Run("run-a", "2026-06-02T09:00:00-04:00", scenarios=[Scenario("ok", status="PASS")]),
        Run("run-z", "2026-06-02 12:00:00+00:00", scenarios=[Scenario("bad", status="FAIL")]),
        Run("run-b", "2026-06-02T11:00:00Z", scenarios=[Scenario("old", status="FAIL")]),
    ]
    html = render_runs(runs, tmp_path).read_text()
    assert render_index(runs[::-1], tmp_path).read_text() == html
    rows = html.split("<tbody>")[1].split("</tbody>")[0].split("</tr>")[:-1]
    ids = re.findall(r'href="(run-.)/index.html"', html)
    assert ids == ["run-a", "run-z", "run-b"]
    id_ranks = re.findall(r'data-id-rank="(\d+)"', html)
    assert dict(zip(id_ranks, ids, strict=True)) == {"0": "run-z", "1": "run-b", "2": "run-a"}
    assert ">Latest<" in rows[0] and "2026-06-02 13:00:00 UTC" in rows[0]
    assert "Latest failure" in rows[1] and "2026-06-02 12:00:00 UTC" in rows[1]
    assert "Latest" not in rows[2] and "2026-06-02 11:00:00 UTC" in rows[2]
    assert ">Project<" not in html and ">Chart<" not in html


def test_history_bars_and_filter_values_cover_mixed_and_empty_runs(tmp_path: Path) -> None:
    run = Run(
        "mixed",
        "2026-01-03T00:00:00Z",
        suite='test "<suite>"',
        scenarios=[
            Scenario("bad", status="FAIL"),
            Scenario("one", status="PASS"),
            Scenario("two", status="PASS"),
            Scenario("pending"),
        ],
    )
    html = render_runs([run, Run("empty", "invalid")], tmp_path).read_text()
    assert html.count("Latest") == 1 and "Latest run · failed" in html
    assert html.count('class="result-bar"') == 1
    assert re.findall(r'style="flex: (\d+)"', html) == ["2", "1", "1"]
    assert 'data-statuses="PASS,FAIL,UNTESTED"' in html
    assert 'data-suite="test &#34;&lt;suite&gt;&#34;"' in html
    assert "<suite>" not in html
    assert "PASS · 2" in html and "FAIL · 1" in html and "UNTESTED · 1" in html
    assert "0 scenarios" in html and "Time unavailable" in html
    assert 'value="suite"' in html and 'value="status"' in html
    for status in ("PASS", "FAIL", "UNTESTED"):
        assert f'value="{status}"' in html


def test_empty_build_publishes_run_history_with_a_next_step(tmp_path: Path) -> None:
    reports, scenarios, out = tmp_path / "reports", tmp_path / "scenarios", tmp_path / "dist"
    reports.mkdir()
    scenarios.mkdir()
    args = ["build", "--reports", str(reports), "--scenarios", str(scenarios), "--out", str(out)]
    assert main(args) == 0
    html = (out / "runs.html").read_text()
    assert (out / "index.html").read_text() == html
    assert "No runs yet" in html and 'href="getting-started.html">Run your first test' in html
    assert "<table" not in html and "<select" not in html
