"""Recommendations must stay useful when opened as a static report."""

import re
from pathlib import Path

from testgrid.render import render_recommendations


def _rec(name: str, status: str, severity: str = "low") -> dict[str, object]:
    return {
        "id": f"rec-{name}",
        "scenario_id": name,
        "title": f"No rule matched this failure in scenario '{name}'. Read the assert log.",
        "detail": f"Check <{name}>",
        "run_refs": ["run-001"],
        "category": "unclassified",
        "severity": severity,
        "status": status,
    }


def test_active_groups_lead_and_history_starts_collapsed(tmp_path: Path) -> None:
    recs = [
        _rec("done", "fixed"),
        _rec("minor", "open"),
        _rec("waived", "dismissed"),
        _rec("pending", "in_progress"),
        _rec("urgent", "open", "high"),
    ]
    html = render_recommendations(tmp_path, recs).read_text()
    assert re.findall(r'<details class="rec-group" data-group="(\w+)"( open)?>', html) == [
        ("open", " open"),
        ("in_progress", " open"),
        ("fixed", ""),
        ("dismissed", ""),
    ]
    titles = re.findall(r'<span class="rec-title">([^<]+)</span>', html)
    assert titles == ["urgent", "minor", "pending", "done", "waived"]
    assert "No rule matched this failure" not in html
    assert "Check &lt;urgent&gt;" in html
    assert html.count('href="run-001/index.html"') == len(recs)


def test_tags_label_each_category_and_severity_pair_once_per_status(tmp_path: Path) -> None:
    recs = [
        _rec("one", "open"),
        _rec("two", "open"),
        _rec("first", "fixed"),
        {**_rec("other", "fixed"), "category": "chart-fix"},
        _rec("second", "fixed"),
        _rec("urgent", "fixed", "high"),
    ]
    html = render_recommendations(tmp_path, recs).read_text()
    active, history = html.split('data-group="open"')[1].split('data-group="fixed"')
    header, rows = active.split("</summary>", 1)
    assert ">unclassified</span>" in header and ">low</span>" in header
    assert "rec-tag" not in rows
    assert rows.count('data-category="unclassified" data-severity="low"') == 2

    # Mixed groups must keep each label next to its rows, with urgent items first.
    labels_and_titles = re.findall(r'<span class="rec-(?:tag [^"]+|title)">([^<]+)</span>', history)
    assert labels_and_titles == [
        "unclassified",
        "high",
        "urgent",
        "unclassified",
        "low",
        "first",
        "second",
        "chart-fix",
        "low",
        "other",
    ]


def test_category_filter_offers_chart_gap(tmp_path: Path) -> None:
    html = render_recommendations(
        tmp_path, [{**_rec("gap", "open"), "category": "chart-gap"}]
    ).read_text()
    assert '<option value="chart-gap">chart-gap</option>' in html
    assert 'data-category="chart-gap"' in html


def test_static_actions_are_scoped_to_active_rows(tmp_path: Path) -> None:
    recs = [_rec(s, s) for s in ("fixed", "dismissed", "open", "in_progress")]
    html = render_recommendations(tmp_path, recs).read_text()
    assert "helm-testgrid-matrix dismiss" not in html
    assert "innerHTML" not in html and "onclick=" not in html
    assert "Restore hidden" in html and "Clear filters" in html
    for rec in recs:
        row = html.split(f'data-status="{rec["status"]}"')[1].split("</details>")[0]
        active = rec["status"] in ("open", "in_progress")
        assert ("Dismiss until reload" in row) == active
        assert ("Copy fix command" in row) == active
        assert (f"helm-testgrid-matrix fix {rec['id']}" in row) == active


def test_empty_report_links_to_next_step(tmp_path: Path) -> None:
    html = render_recommendations(tmp_path, []).read_text()
    assert "No recommendations" in html
    assert 'href="getting-started.html">Run a test</a>' in html
    assert "rec-filter-category" not in html
