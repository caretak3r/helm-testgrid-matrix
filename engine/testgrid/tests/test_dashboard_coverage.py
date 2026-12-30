"""Capability coverage (supported/declared) and the Kubernetes version axis."""

import re
from pathlib import Path

from testgrid.cli import main
from testgrid.collect import Run, Scenario
from testgrid.render import (
    Coverage,
    SupportMatrixEntry,
    capability_coverage,
    matrix_view,
    render_support_matrix,
)


def _catalog(tmp_path: Path, files: dict[str, str]) -> Path:
    """files maps `category/id` to extra scenario YAML lines."""
    root = tmp_path / "scenarios"
    for key, extra in files.items():
        category, sid = key.split("/")
        (root / category).mkdir(parents=True, exist_ok=True)
        (root / category / f"{sid}.yaml").write_text(
            f"id: {sid}\nintegration: {category}-{sid.split('-')[0]}\n{extra}"
        )
    return root


def _run(rid: str, version: str, stamp: str, results: dict[str, str]) -> Run:
    return Run(
        run_id=rid,
        timestamp_utc=stamp,
        k8s_version=version,
        scenarios=[Scenario(sid, status=st) for sid, st in results.items()],
    )


def _entry(sid: str, cap: str, authored: bool = False) -> SupportMatrixEntry:
    return SupportMatrixEntry(sid, sid, "net", cap, None, "", "", None, authored)


def test_score_counts_a_capability_once_with_a_pass_and_no_failure() -> None:
    entries = [
        _entry("ok-1", "ok"),
        _entry("ok-2", "ok"),  # SKIP beside a PASS does not cancel it
        _entry("mixed-1", "mixed"),
        _entry("mixed-2", "mixed"),  # one FAIL cancels the PASS
        _entry("partial-1", "partial"),
        _entry("partial-2", "partial"),
        _entry("skipped-1", "skipped"),
        _entry("cloud-1", "cloud", authored=True),
        _entry("impossible-1", "impossible"),
        _entry("untested-1", "untested"),
    ]
    statuses = {
        "ok-1": "PASS",
        "ok-2": "SKIP",
        "mixed-1": "PASS",
        "mixed-2": "FAIL",
        "partial-1": "PASS",
        "partial-2": "PARTIAL",
        "skipped-1": "SKIP",
        "cloud-1": "PASS",  # authored-only never counts as verified
        "impossible-1": "IMPOSSIBLE",
    }
    assert capability_coverage(entries, statuses) == Coverage(1, 7)
    assert Coverage(1, 7).label == "1/7 (14%)"


def test_zero_declared_is_not_available_instead_of_a_division_error() -> None:
    assert capability_coverage([], {}) == Coverage(0, 0)
    assert Coverage(0, 0).label == "n/a"


def test_matrix_headline_scores_capabilities_not_scenarios(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": "", "net/alpha-2": "", "net/beta-1": ""})
    run = _run("run-1", "v1.30.0", "2026-06-01T00:00:00Z", {"alpha-1": "PASS", "beta-1": "FAIL"})
    html = render_support_matrix(catalog, None, [run], tmp_path).read_text()
    summary = html.split('class="support-matrix-summary"', 1)[1].split("</div>", 1)[0]
    assert "Capability coverage <strong>1/2 (50%)</strong>" in summary


def test_scenario_unsupported_intents_do_not_change_the_verdict() -> None:
    passing = Scenario("a-1", status="PASS", unsupported_intents={"ingress": "no controller"})
    view = matrix_view({"net": [_entry("a-1", "a")]}, [Run("r", scenarios=[passing])])
    assert view.coverage == Coverage(1, 1)


def test_version_axis_scores_each_version_from_its_own_runs(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": "", "net/beta-1": ""})
    runs = [
        _run("run-a", "1.30.0", "2026-06-01T00:00:00Z", {"alpha-1": "PASS", "beta-1": "PASS"}),
        _run("run-b", "v1.31.0", "2026-06-02T00:00:00Z", {"alpha-1": "PASS", "beta-1": "FAIL"}),
        _run("run-c", "v1.31.0", "2026-06-03T00:00:00Z", {"alpha-1": "FAIL"}),
        _run("run-d", "v1.30.0, v1.31.0", "2026-06-04T00:00:00Z", {"alpha-1": "PASS"}),
    ]
    html = render_support_matrix(catalog, None, runs, tmp_path).read_text()
    items = re.findall(r'data-k8s-version="([^"]*)">[^<]*<strong>([^<]*)</strong>', html)
    # Newest version first. `1.30.0` and `v1.30.0` are one version; a mixed run keeps its own label.
    assert items == [
        ("v1.31.0", "0/2 (0%)"),
        ("v1.30.0", "2/2 (100%)"),
        ("v1.30.0, v1.31.0", "1/2 (50%)"),
    ]
    assert re.findall(r'class="sm-k8s">([^<]*)<', html) == [
        "v1.30.0, v1.31.0",
        "v1.31.0",
        "v1.31.0",
        "v1.30.0",
    ]


def test_run_without_a_version_gets_an_explicit_unknown_column_and_row(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": ""})
    runs = [
        _run("run-old", "", "2026-06-01T00:00:00Z", {"alpha-1": "PASS"}),
        _run("run-new", "v1.33.0", "2026-06-02T00:00:00Z", {"alpha-1": "FAIL"}),
    ]
    html = render_support_matrix(catalog, None, runs, tmp_path).read_text()
    assert re.findall(r'data-k8s-version="([^"]*)"', html) == ["v1.33.0", "unknown"]
    assert re.findall(r'class="sm-k8s">([^<]*)<', html) == ["v1.33.0", "unknown"]
    assert 'data-k8s-version="unknown">unknown <strong>1/1 (100%)</strong>' in html


def test_huge_version_number_does_not_crash_the_build(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": ""})
    runs = [
        _run("run-a", "9" * 4400, "2026-06-01T00:00:00Z", {"alpha-1": "PASS"}),
        _run("run-b", "1.30.0", "2026-06-02T00:00:00Z", {"alpha-1": "PASS"}),
    ]
    html = render_support_matrix(catalog, None, runs, tmp_path).read_text()
    assert len(re.findall(r'data-k8s-version="', html)) == 2


def test_version_text_without_digits_sorts_after_real_versions_and_before_unknown(
    tmp_path: Path,
) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": ""})
    runs = [
        _run("run-a", "", "2026-06-01T00:00:00Z", {"alpha-1": "PASS"}),
        _run("run-b", "latest", "2026-06-02T00:00:00Z", {"alpha-1": "PASS"}),
        _run("run-c", "v1.30.0", "2026-06-03T00:00:00Z", {"alpha-1": "PASS"}),
    ]
    html = render_support_matrix(catalog, None, runs, tmp_path).read_text()
    assert re.findall(r'data-k8s-version="([^"]*)"', html) == ["v1.30.0", "latest", "unknown"]


def test_unknown_stays_last_when_a_digitless_label_sorts_after_it(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": ""})
    runs = [
        _run("run-a", "", "2026-06-01T00:00:00Z", {"alpha-1": "PASS"}),
        _run("run-b", "vnext", "2026-06-02T00:00:00Z", {"alpha-1": "PASS"}),
    ]
    html = render_support_matrix(catalog, None, runs, tmp_path).read_text()
    assert re.findall(r'data-k8s-version="([^"]*)"', html) == ["vnext", "unknown"]


def test_versions_compare_each_number_whole(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": ""})
    versions = ["1.9", "1.30", "1.99", "1.100", "1.99999999", "1.123456789"]
    runs = [
        _run(f"run-{n}", v, f"2026-06-0{n + 1}T00:00:00Z", {"alpha-1": "PASS"})
        for n, v in enumerate(versions)
    ]
    html = render_support_matrix(catalog, None, runs, tmp_path).read_text()
    # Newest first: a longer number wins over a shorter one, so v1.30 precedes v1.9.
    assert re.findall(r'data-k8s-version="([^"]*)"', html) == [
        "v1.123456789",
        "v1.99999999",
        "v1.100",
        "v1.99",
        "v1.30",
        "v1.9",
    ]


def test_score_tooltip_names_what_is_counted(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": ""})
    run = _run("run-1", "v1.30.0", "2026-06-01T00:00:00Z", {"alpha-1": "PASS"})
    html = render_support_matrix(catalog, None, [run], tmp_path).read_text()
    assert (
        'title="Capabilities (category/integration) with a PASS and no FAIL, over capabilities '
        "declared in the catalog. Each scenario counts its latest result across all Kubernetes "
        'versions shown."'
    ) in html


def test_version_text_from_run_meta_is_escaped(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": ""})
    hostile = '<script>alert("k8s")</script>'
    run = _run("run-x", hostile, "2026-06-01T00:00:00Z", {"alpha-1": "PASS"})
    html = render_support_matrix(catalog, None, [run], tmp_path).read_text()
    assert "<script>alert" not in html
    assert "&lt;script&gt;alert(&#34;k8s&#34;)&lt;/script&gt;" in html


def test_build_shows_the_score_on_home_and_the_matrix(tmp_path: Path) -> None:
    catalog = _catalog(tmp_path, {"net/alpha-1": "", "net/beta-1": ""})
    run = tmp_path / "reports/run-1"
    (run / "agent-1").mkdir(parents=True)
    (run / "run-meta.yaml").write_text(
        "run_id: run-1\ntimestamp_utc: '2026-06-01T00:00:00Z'\nk8s_version: v1.30.0\n"
    )
    (run / "agent-1/result.yaml").write_text(
        "results:\n- scenario_id: alpha-1\n  status: PASS\n- scenario_id: beta-1\n  status: SKIP\n"
    )
    out = tmp_path / "dist"
    args = ["--scenarios", str(catalog), "--reports", str(tmp_path / "reports"), "--out", str(out)]
    assert main(["build", *args]) == 0
    for page in ("home.html", "support-matrix.html"):
        assert "Capability coverage <strong>1/2 (50%)</strong>" in (out / page).read_text()
    assert (
        'data-k8s-version="v1.30.0">v1.30.0 <strong>1/2 (50%)</strong>'
        in (out / "support-matrix.html").read_text()
    )
