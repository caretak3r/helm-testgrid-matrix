"""Shared page layout across the static dashboard, including the legacy index."""

import re
from pathlib import Path

from testgrid.collect import Assertion, Run, Scenario
from testgrid.render import (
    HomeSummary,
    render_getting_started,
    render_home,
    render_index,
    render_recommendations,
    render_run,
    render_runs,
    render_support_matrix,
    render_versions,
)


def test_dashboard_pages_share_navigation_and_breadcrumbs(tmp_path: Path) -> None:
    run = Run(run_id="run-1", scenarios=[])
    scenarios = tmp_path / "scenarios"
    scenarios.mkdir()
    pages = [
        (render_home(HomeSummary(run_count=1), tmp_path), "home.html"),
        (render_index([run], tmp_path), "runs.html"),
        (render_runs([run], tmp_path), "runs.html"),
        (render_run(run, tmp_path), "../runs.html"),
        (render_support_matrix(scenarios, None, [run], tmp_path), "support-matrix.html"),
        (render_recommendations(tmp_path), "recommendations.html"),
        (render_versions(tmp_path, merged_config={}), "versions.html"),
        (render_getting_started({}, False, out_dir=tmp_path), "getting-started.html"),
    ]

    for page, active_href in pages:
        html = page.read_text(encoding="utf-8")
        assert html.count('name="viewport"') == 1
        assert "width=device-width" in html
        assert html.count("<header") == html.count("<nav") == html.count("<h1") == 1
        assert html.count('aria-current="page"') == 1
        nav = html.split("<nav", 1)[1].split("</nav>", 1)[0]
        assert nav.count("<a ") == 6
        active = nav.split('aria-current="page"')[0].rsplit("<a ", 1)[1]
        assert f'href="{active_href}"' in active
        trail = html.split('aria-label="Breadcrumb"', 1)[1].split("</ol>", 1)[0]
        if page.parent != tmp_path:
            assert 'href="../home.html"' in trail
            assert 'href="../runs.html"' in trail
            assert run.run_id in trail
        elif active_href != "home.html":
            assert 'href="home.html"' in trail


def test_run_omits_empty_scenario_columns_and_names_them_once(tmp_path: Path) -> None:
    run = Run(
        run_id="sample",
        scenarios=[
            Scenario(id="probe", status="PASS"),
            Scenario(id="other", cluster_provider="—", tags=["—"]),
        ],
    )
    html = render_run(run, tmp_path).read_text()
    table = html.split('<table class="standalone-table">', 1)[1].split("</table>", 1)[0]
    assert re.findall(r"<th\b[^>]*>([^<]+)</th>", table) == ["Scenario", "Status"]
    assert table.count("</td>") == 2
    assert 'href="#probe"' in table and "PASS" in table
    assert html.count("Hidden empty columns — Cluster shape, Tags, Asserts, Agent.") == 1
    assert "Asserts show passes" not in html


def test_scenario_columns_use_data_across_standalones_and_variants(tmp_path: Path) -> None:
    variants = [Scenario(id=f"web-{i}", mechanisms=["addon:web"]) for i in range(3)]
    variants[1].asserts = [Assertion(type="ready", status="FAIL")]
    variants[1].agent = 0
    run = Run(
        run_id="sample",
        scenarios=[Scenario(id="solo", cluster_addons=["dns"]), *variants],
    )
    html = render_run(run, tmp_path).read_text()
    tables = re.findall(r"<table\b.*?</table>", html, re.S)
    assert len(tables) == 2
    for table, size in zip(tables, [1, 3], strict=True):
        headers = re.findall(r"<th\b[^>]*>([^<]+)</th>", table)
        assert headers == ["Scenario", "Cluster shape", "Asserts", "Status", "Agent"]
        rows = table.split("data-status=")[1:]
        assert len(rows) == size and all(row.count("</td>") == 4 for row in rows)
    assert "dns" in tables[0] and ">0/1<" in tables[1] and ">0<" in tables[1]
    assert html.count("Hidden empty columns — Tags.") == 1

    variants[2].tags = ["smoke"]
    html = render_run(run, tmp_path).read_text()
    assert html.count(">Tags</th>") == 2 and "Hidden empty columns" not in html
