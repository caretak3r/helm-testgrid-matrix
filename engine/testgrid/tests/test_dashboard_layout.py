"""Shared page layout across the static dashboard, including the legacy index."""

from pathlib import Path

from testgrid.collect import Run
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
