"""Shared page layout across the static dashboard, including the legacy index."""

import re
from pathlib import Path
from xml.etree import ElementTree

from testgrid.collect import Assertion, Run, Scenario
from testgrid.render import (
    HomeSummary,
    render_getting_started,
    render_home,
    render_index,
    render_profile,
    render_recommendations,
    render_run,
    render_runs,
    render_support_matrix,
    render_versions,
)


def _dashboard_pages(tmp_path: Path, run: Run) -> list[tuple[Path, str]]:
    scenarios = tmp_path / "scenarios"
    scenarios.mkdir()
    return [
        (render_home(HomeSummary(run_count=1), tmp_path), "home.html"),
        (render_index([run], tmp_path), "runs.html"),
        (render_runs([run], tmp_path), "runs.html"),
        (render_run(run, tmp_path), "../runs.html"),
        (render_support_matrix(scenarios, None, [run], tmp_path), "support-matrix.html"),
        (render_recommendations(tmp_path), "recommendations.html"),
        (render_versions(tmp_path, merged_config={}), "versions.html"),
        (render_profile(tmp_path), "profile.html"),
        (render_getting_started({}, False, out_dir=tmp_path), "getting-started.html"),
    ]


def test_first_tab_reaches_skip_link_to_focusable_main(tmp_path: Path) -> None:
    run = Run(run_id="run-1", scenarios=[Scenario(id="main-content")])
    for page, _ in _dashboard_pages(tmp_path, run):
        body = page.read_text(encoding="utf-8").split("<body>", 1)[1].lstrip()
        skip = re.match(r'<a class="skip-link" href="#([^"]+)">Skip to content</a>', body)
        assert skip, page
        assert not re.search(r'\btabindex="[1-9]', body), page
        target = skip.group(1)
        assert body.count(f'id="{target}"') == 1, page
        assert f'<main id="{target}" tabindex="-1">' in body, page


def test_dashboard_pages_share_navigation_and_breadcrumbs(tmp_path: Path) -> None:
    run = Run(run_id="run-1", scenarios=[])
    for page, active_href in _dashboard_pages(tmp_path, run):
        html = page.read_text(encoding="utf-8")
        assert html.count('name="viewport"') == 1
        assert "width=device-width" in html
        assert html.count("<header") == html.count("<nav") == html.count("<h1") == 1
        assert html.count('aria-current="page"') == 1
        nav = html.split("<nav", 1)[1].split("</nav>", 1)[0]
        assert nav.count("<a ") == 7
        active = nav.split('aria-current="page"')[0].rsplit("<a ", 1)[1]
        assert f'href="{active_href}"' in active
        trail = html.split('aria-label="Breadcrumb"', 1)[1].split("</ol>", 1)[0]
        if page.parent != tmp_path:
            assert 'href="../home.html"' in trail
            assert 'href="../runs.html"' in trail
            assert run.run_id in trail
        elif active_href != "home.html":
            assert 'href="home.html"' in trail


def test_dashboard_shows_the_same_utc_start_time_on_every_page(tmp_path: Path) -> None:
    catalog = tmp_path / "scenarios"
    (catalog / "network").mkdir(parents=True)
    (catalog / "network/probe.yaml").write_text("id: probe\n")
    for stamp, expected in [
        ("2026-06-09 12:55:05+00:00", "2026-06-09 12:55:05 UTC"),
        ("2026-06-10T00:30:42.123+05:30", "2026-06-09 19:00:42 UTC"),
    ]:
        run = Run("run-a", stamp, scenarios=[Scenario("probe", status="PASS")])
        pages = [
            (render_run(run, tmp_path), 2),  # Summary and expanded information.
            (render_home(HomeSummary(run_count=1), tmp_path, runs=[run]), 2),
            (render_runs([run], tmp_path), 1),
            (render_index([run], tmp_path), 1),
            (render_support_matrix(catalog, None, [run], tmp_path), 1),
        ]
        for page, count in pages:
            text = re.sub(r"<[^>]+>", "", page.read_text())
            assert "+00:00" not in text and "+05:30" not in text, page
            assert text.count(expected) == count, page


def test_run_tables_read_status_before_the_scenario_link(tmp_path: Path) -> None:
    variants = [
        Scenario(id=f"web-{i}", mechanisms=["addon:web"], status=status)
        for i, status in enumerate(["PASS", "FAIL", "UNKNOWN"])
    ]
    run = Run("sample", scenarios=[Scenario(id="solo", status="PASS", tags=["smoke"]), *variants])
    html = render_run(run, tmp_path).read_text()
    tables = re.findall(r"<table\b.*?</table>", html, re.S)
    assert len(tables) == 2
    for markup, size in zip(tables, [1, 3], strict=True):
        table = ElementTree.fromstring(markup)
        header = table.find("thead/tr")
        assert header is not None and header[0].text == "Status"
        assert header[0].tag == "th" and header[0].get("scope") == "col"
        assert header[1].text == "Scenario"
        rows = table.findall("tbody/tr")
        assert len(rows) == size
        for row in rows:
            assert row[0].tag == "td" and row.attrib["data-status"] in row[0].itertext()
            assert row[1].get("scope") == "row" and row[1].find("a[@href]") is not None


def test_run_scenario_links_expose_full_names_and_open_matching_details(tmp_path: Path) -> None:
    scenarios = [
        Scenario(id="solo", name='Check "frontend" & <backend> in every namespace', tags=["smoke"]),
        Scenario(id="web-a", name="Ingress with a default backend", mechanisms=["addon:web"]),
        Scenario(id="web-b", name="Ingress with custom routing", mechanisms=["addon:web"]),
        Scenario(id="web-without-a-display-name", mechanisms=["addon:web"]),
    ]
    html = render_run(Run("sample", scenarios=scenarios), tmp_path).read_text()
    tables = re.findall(r"<table\b.*?</table>", html, re.S)
    assert len(tables) == 2
    start = html.index('<details class="cap-details">')
    details = ElementTree.fromstring(html[start : html.index("<script>", start)])
    names = {s.id: s.name or s.id for s in scenarios}
    for table in tables:
        for link in ElementTree.fromstring(table).findall("tbody/tr/th/a"):
            sid = link.attrib["href"].removeprefix("#")
            expected = names.pop(sid)
            label = link.find("span") if expected != sid else link.find("code")
            assert label is not None and label.text == label.get("title") == expected
            summary = details.find(f"details[@id='{sid}']/summary")
            assert summary is not None and expected in summary.itertext()
    assert not names


def test_run_scroll_cues_have_independent_frames(tmp_path: Path) -> None:
    variants = [Scenario(id=f"web-{i}", mechanisms=["addon:web"]) for i in range(3)]
    run = Run("sample", scenarios=[Scenario(id="solo", tags=["smoke"]), *variants])
    html = render_run(run, tmp_path).read_text()
    frames = re.findall(
        r'<div class="scroll-frame">\s*<(?:div|section|details) class="([^"]+)"', html
    )
    assert frames == ["run-filters", "matrix", "integration-group matrix-details"]
    # Scrolling the standalone results must not move a variant table or cover its cue.
    assert html.index("</section>", html.index('<section class="matrix"')) < html.index(
        '<details class="integration-group'
    )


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
    assert re.findall(r"<th\b[^>]*>([^<]+)</th>", table) == ["Status", "Scenario"]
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
        assert headers == ["Status", "Scenario", "Cluster shape", "Asserts", "Agent"]
        rows = table.split("data-status=")[1:]
        assert len(rows) == size and all(row.count("</td>") == 4 for row in rows)
    assert "dns" in tables[0] and ">0/1<" in tables[1] and ">0<" in tables[1]
    assert html.count("Hidden empty columns — Tags.") == 1

    variants[2].tags = ["smoke"]
    html = render_run(run, tmp_path).read_text()
    assert html.count(">Tags</th>") == 2 and "Hidden empty columns" not in html
