"""Empty dashboard actions must lead to real pages, even without a catalog."""

from pathlib import Path

from testgrid.cli import main


def test_passing_run_links_to_matrix_when_catalog_is_missing(tmp_path: Path) -> None:
    reports = tmp_path / "reports"
    run = reports / "run-green"
    (run / "agent-1").mkdir(parents=True)
    (run / "run-meta.yaml").write_text("run_id: run-green\n")
    (run / "agent-1/result.yaml").write_text("results:\n- scenario_id: demo\n  status: PASS\n")
    out = tmp_path / "dist"
    args = ["build", "--reports", str(reports), "--out", str(out), "--scenarios"]
    catalog = tmp_path / "scenarios"
    (catalog / "network").mkdir(parents=True)
    (catalog / "network/demo.yaml").write_text("id: demo\n")
    assert main([*args, str(catalog)]) == 0
    assert "100.0% passing" in (out / "support-matrix.html").read_text()

    # A rebuild must replace the old matrix instead of advertising stale coverage.
    assert main([*args, str(tmp_path / "missing")]) == 0
    detail = (out / "run-green/index.html").read_text()
    assert 'href="../support-matrix.html">Check coverage across runs' in detail
    for name in ("home.html", "support-matrix.html"):
        html = (out / name).read_text()
        assert "scenario directory" in html and "--scenarios" in html
        assert "% passing" not in html and "sm-table" not in html
    assert 'href="runs.html">View run results' in (out / "support-matrix.html").read_text()


def test_first_build_with_empty_catalog_links_to_setup(tmp_path: Path) -> None:
    reports, scenarios, out = (tmp_path / name for name in ("reports", "scenarios", "dist"))
    reports.mkdir()
    scenarios.mkdir()
    assert (
        main(["build", "--reports", str(reports), "--scenarios", str(scenarios), "--out", str(out)])
        == 0
    )
    for name in ("home.html", "support-matrix.html"):
        html = (out / name).read_text()
        assert "0 scenarios in the catalog" in html and "Add scenarios" in html
        assert "% passing" not in html
    for name in (
        "home.html",
        "support-matrix.html",
        "runs.html",
        "index.html",
        "recommendations.html",
    ):
        html = (out / name).read_text()
        assert 'href="getting-started.html">Run ' in html
    assert (out / "getting-started.html").is_file()
