"""The matrix compares recent runs without losing older scenario results."""

import re
from pathlib import Path
from xml.etree import ElementTree

from testgrid.collect import Run, Scenario
from testgrid.render import render_support_matrix


def test_matrix_exposes_full_names_in_titles_and_expanded_rows(tmp_path: Path) -> None:
    category = tmp_path / "scenarios/network"
    category.mkdir(parents=True)
    names = {
        "policy": 'NetworkPolicy for "frontend" & <backend> when enabled (ON)',
        "mesh": "Istio Service Mesh — PeerAuthentication lifecycle",
        "unnamed": "",
    }
    for sid, name in names.items():
        (category / f"{sid}.yaml").write_text(f"id: {sid}\nname: '{name}'\n")

    html = render_support_matrix(category.parent, None, [], tmp_path).read_text()
    body = ElementTree.fromstring(html[html.index("<tbody>") : html.index("</table>")])
    assert {row.attrib["data-scenario-id"] for row in body} == names.keys()
    for row in body:
        sid = row.attrib["data-scenario-id"]
        expected = names[sid] or sid
        label = row.find("th/details/summary/span")
        assert label is not None and label.text == expected
        assert label.get("title") == expected
        info = row.find("th/details/div[@class='sm-info']")
        assert info is not None and expected in (text.strip() for text in info.itertext())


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


def test_matrix_labels_current_and_historical_failures_separately(tmp_path: Path) -> None:
    category = tmp_path / "scenarios/network"
    category.mkdir(parents=True)
    for sid in ("broken", "recovered", "clean"):
        (category / f"{sid}.yaml").write_text(f"id: {sid}\n")
    older = Run(run_id="run-1", scenarios=[Scenario("recovered", status="FAIL")])
    latest = Run(
        run_id="run-2",
        scenarios=[
            Scenario("broken", status="FAIL"),
            Scenario("recovered", status="PASS"),
            Scenario("clean", status="PASS"),
        ],
    )

    html = render_support_matrix(category.parent, None, [older, latest], tmp_path).read_text()
    summary = html.split('class="support-matrix-summary"', 1)[1].split("</div>", 1)[0]
    assert "Failing now: 1" in summary
    body = html.split("<tbody>")[1].split("</tbody>")[0]
    assert (
        body.index(">Failing now<")
        < body.index('title="broken"')
        < body.index(">Failed in a shown run<")
        < body.index('title="recovered"')
        < body.index(">Other scenarios<")
        < body.index('title="clean"')
    )


def test_matrix_prioritizes_latest_then_most_recent_visible_failures(tmp_path: Path) -> None:
    category = tmp_path / "scenarios/network"
    category.mkdir(parents=True)
    for sid in ("absent", "ancient", "cloud", "older", "recent", "still-broken", "z-clean"):
        tier = "authored-only" if sid == "cloud" else "live"
        integration = "alpha" if sid == "z-clean" else "beta"
        (category / f"{sid}.yaml").write_text(
            f"id: {sid}\ntier: {tier}\nintegration: {integration}\n"
        )

    runs = [Run(run_id=f"run-{i}") for i in range(6)]
    # The oldest run is outside the grid, but still supplies the latest result for one row.
    runs[0].scenarios = [Scenario(sid, status="FAIL") for sid in ("ancient", "still-broken")]
    runs[1].scenarios = [Scenario(sid, status="FAIL") for sid in ("older", "recent")]
    runs[4].scenarios = [Scenario(sid, status="FAIL") for sid in ("recent", "cloud")]
    runs[5].scenarios = [Scenario(sid, status="PASS") for sid in ("ancient", "older", "recent")]

    html = render_support_matrix(category.parent, None, runs, tmp_path).read_text()
    assert re.findall(r'data-scenario-id="([^"]+)"', html) == [
        "still-broken",
        "recent",
        "older",
        "z-clean",
        "absent",
        "ancient",
        "cloud",
    ]
    sort = html.split('id="sm-sort"', 1)[1].split("</select>", 1)[0]
    assert "selected>Failures first</option>" in sort
    assert ">Integration</option>" in sort and ">Scenario id</option>" in sort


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
