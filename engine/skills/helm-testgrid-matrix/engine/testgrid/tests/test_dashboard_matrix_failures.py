"""Matrix failures lead to the run that produced each verdict."""

from pathlib import Path

from testgrid.collect import Run, Scenario
from testgrid.render import render_run, render_support_matrix


def test_latest_failure_links_beyond_the_visible_history(tmp_path: Path) -> None:
    category = tmp_path / "scenarios/network"
    category.mkdir(parents=True)
    (category / "probe.yaml").write_text("id: probe\n")
    failed = Run(run_id="run-0", scenarios=[Scenario("probe", status="FAIL")])
    runs = [failed, *(Run(run_id=f"run-{i}") for i in range(1, 6))]
    render_run(failed, tmp_path)

    html = render_support_matrix(category.parent, None, runs, tmp_path).read_text()
    assert 'data-run-id="run-0"' not in html
    assert html.count('href="run-0/index.html#probe"') == 1
    assert "Latest FAIL for probe in run-0" in html


def test_historical_failures_link_only_to_their_own_rendered_run(tmp_path: Path) -> None:
    category = tmp_path / "scenarios/network"
    category.mkdir(parents=True)
    (category / "probe.yaml").write_text("id: probe\n")
    old = Run(run_id="run-1", scenarios=[Scenario("probe", status="FAIL")])
    new = Run(run_id="run-2", scenarios=[Scenario("probe", status="FAIL")])
    render_run(old, tmp_path)

    # A partial build must not send the latest failure to the older report.
    html = render_support_matrix(category.parent, None, [new, old], tmp_path).read_text()
    assert html.count('href="run-1/index.html#probe"') == 1
    assert "run-2/index.html" not in html
    assert "Latest FAIL" not in html

    new.scenarios.append(Scenario("probe", status="PASS"))
    render_run(new, tmp_path)
    html = render_support_matrix(category.parent, None, [old, new], tmp_path).read_text()
    assert 'data-status="PASS"' in html
    assert html.count('href="run-1/index.html#probe"') == 1
    assert "run-2/index.html#probe" not in html
