"""Dashboard health must distinguish one run from the entire catalog."""

import re
from pathlib import Path

from testgrid.cli import main
from testgrid.collect import Run, Scenario
from testgrid.render import HomeSummary, render_home


def test_build_uses_one_catalog_summary_and_links_only_current_failures(tmp_path: Path) -> None:
    scenarios = tmp_path / "scenarios"
    category = scenarios / "network"
    category.mkdir(parents=True)
    for sid in ("broken", "recovered", "new", "waiting", "absent", "cloud"):
        tier = "authored-only" if sid == "cloud" else "live"
        (category / f"{sid}.yaml").write_text(f"id: {sid}\ntier: {tier}\n")

    reports = tmp_path / "reports"
    for rid, stamp, results in [
        ("run-z", "2026-06-01T12:00:00Z", {"broken": "FAIL", "recovered": "FAIL"}),
        (
            "run-a",
            "2026-06-01T09:00:00-04:00",
            {"new": "FAIL", "recovered": "PASS", "waiting": "UNTESTED", "other": "PASS"},
        ),
    ]:
        directory = reports / rid
        (directory / "agent-1").mkdir(parents=True)
        (directory / "run-meta.yaml").write_text(f"run_id: {rid}\ntimestamp_utc: '{stamp}'\n")
        (directory / "agent-1/result.yaml").write_text(
            "results:\n"
            + "".join(f"- scenario_id: {sid}\n  status: {st}\n" for sid, st in results.items())
        )

    args = ["build", "--scenarios", str(scenarios), "--reports", str(reports)]
    out = tmp_path / "dist"
    assert main([*args, "--out", str(out)]) == 0
    home = (out / "home.html").read_text()
    matrix = (out / "support-matrix.html").read_text()
    latest = home.split('class="home-card latest-run"')[1].split("</section>")[0]
    assert "run-a/index.html" in latest and "2026-06-01 13:00:00 UTC" in latest
    assert "FAIL</span></h2>" in latest
    assert "PASS · 2" in latest and "FAIL · 1" in latest and "UNTESTED · 1" in latest
    assert re.findall(r'style="flex: (\d+)"', latest) == ["2", "1", "1"]
    assert home.index("#new") < home.index("#broken")
    assert 'href="run-z/index.html#broken"' in home and "#recovered" not in home
    assert "home-card-icon" not in home
    assert "2 Open" in home
    for page in (home, matrix):
        assert page.count("% passing") == 1
        assert "16.7% passing (1 of 6)" in page
        assert "3 of 6 run" in page
        for label in ("FAIL · 2", "NOT RUN · 1", "AUTHORED · 1", "UNTESTED · 1"):
            assert label in page

    partial = tmp_path / "partial"
    assert main([*args, "--out", str(partial), "--run", "run-a"]) == 0
    home = (partial / "home.html").read_text()
    assert "run-z/index.html" not in home and "broken" in home
    assert 'href="run-a/index.html#new"' in home


def test_home_does_not_report_pass_for_unknown_results(tmp_path: Path) -> None:
    run = Run(
        run_id="run-<unknown>",
        scenarios=[Scenario("a", status="PASS"), Scenario("b", status="UNKNOWN")],
    )
    html = render_home(HomeSummary(run_count=1), tmp_path, runs=[run]).read_text()
    assert "UNKNOWN</span></h2>" in html
    assert "run-&lt;unknown&gt;" in html


def test_empty_home_offers_next_steps_without_a_percentage(tmp_path: Path) -> None:
    html = render_home(HomeSummary(), tmp_path).read_text()
    assert "No runs yet" in html and "Run your first test" in html
    assert "No open recommendations" in html and "Add scenarios" in html
    assert "% passing" not in html and 'class="result-bar"' not in html
