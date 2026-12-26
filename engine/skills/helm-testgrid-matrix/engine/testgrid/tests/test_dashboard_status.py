"""Status labels must describe results independently of captured artifacts."""

import re
from pathlib import Path

from testgrid.collect import KNOWN_STATUSES, Run, Scenario
from testgrid.render import (
    INSTALL_HINTS,
    render_getting_started,
    render_run,
    render_runs,
    render_support_matrix,
)


def test_matrix_status_is_independent_of_override_availability(tmp_path: Path) -> None:
    scenarios = tmp_path / "scenarios"
    category = scenarios / "network"
    category.mkdir(parents=True)
    for name in ("passes", "fails", "untested", "absent", "cloud"):
        tier = "authored-only" if name == "cloud" else "live"
        (category / f"{name}.yaml").write_text(f"id: {name}\ntier: {tier}\n")
    run = Run(
        run_id="sample",
        scenarios=[
            Scenario(id="passes", status="PASS"),
            Scenario(id="fails", status="FAIL"),
            Scenario(id="untested", status="UNTESTED"),
        ],
    )
    html = render_support_matrix(scenarios, None, [run], tmp_path).read_text()
    for name, status in {
        "passes": "PASS",
        "fails": "FAIL",
        "untested": "UNTESTED",
        "absent": "NOT RUN",
        "cloud": "AUTHORED",
    }.items():
        row = html.split(f'data-scenario-id="{name}"', 1)[1].split("</tr>", 1)[0]
        assert "not yet run" not in row.lower()
        assert row.count('class="badge ') == 1
        assert f"</span>{status}</span>" in row
        assert ("authored, not run locally" in row) == (name == "cloud")


def test_matrix_legend_covers_all_statuses_but_counts_only_latest_results(tmp_path: Path) -> None:
    category = tmp_path / "scenarios/network"
    category.mkdir(parents=True)
    for name in ("probe", "absent"):
        (category / f"{name}.yaml").write_text(f"id: {name}\ntier: live\n")
    older = Run(run_id="run-1", scenarios=[Scenario(id="probe", status="UNKNOWN")])
    latest = Run(run_id="run-2", scenarios=[Scenario(id="probe", status="PASS")])

    html = render_support_matrix(category.parent, None, [older, latest], tmp_path).read_text()
    legend = html.split('class="sm-legend"', 1)[1].split("</div>", 1)[0]
    counts = re.findall(r'<span aria-hidden="true">[^<]+</span>([A-Z ]+) · (\d+)', legend)
    assert dict(counts) == {
        status: "1" if status in ("PASS", "NOT RUN") else "0"
        for status in KNOWN_STATUSES | {"NOT RUN"}
    }
    assert 'class="sm-result status-unknown"' in html


def test_every_result_has_a_distinct_decorative_glyph_and_visible_label(tmp_path: Path) -> None:
    run = Run(
        run_id="sample",
        scenarios=[
            Scenario(id=status.lower(), status=status, mechanisms=[f"addon:{status}"])
            for status in sorted(KNOWN_STATUSES)
        ],
    )
    history = render_runs([run], tmp_path).read_text()
    detail = render_run(run, tmp_path).read_text()
    glyphs = set()
    for status in KNOWN_STATUSES:
        match = re.search(r'<span aria-hidden="true">([^<]+)</span>' + status + " · 1", history)
        assert match, status
        glyphs.add(match[1])
        # Header, mechanism, scenario table and detail summary all agree.
        assert detail.count(f'<span aria-hidden="true">{match[1]}</span>{status}') >= 4
    assert len(glyphs) == len(KNOWN_STATUSES)


def test_setup_failure_preserves_verdict_and_redacts_docker_socket(tmp_path: Path) -> None:
    scenario = Scenario(
        id="failed",
        status="FAIL",
        fail_msg="Cannot connect to Docker at unix:///Users/ci/.docker/run/docker.sock",
    )
    html = render_run(Run(run_id="sample", scenarios=[scenario]), tmp_path).read_text()
    assert "FAIL" in html
    assert "UNTESTED" not in html
    assert "No assertion results" in html
    assert "/Users/" not in html
    assert "~/.docker/run/docker.sock" in html


def test_provider_alternatives_share_one_build_host_check(tmp_path: Path) -> None:
    page = render_getting_started({"kind": True, "k3d": False}, False, out_dir=tmp_path)
    html = page.read_text()
    assert html.count(">Kubernetes (kind/k3d)<") == 1
    providers = html.split('role="group"', 1)[1].split(">kubectl<", 1)[0]
    assert ">kind<" in providers and ">k3d<" in providers
    assert "Installed" in providers and "Optional" in providers
    assert "Missing" not in providers
    assert "build host" in html and "Not detected" in html
    assert ">Not running<" not in html


def test_getting_started_keeps_host_results_inside_closed_details(tmp_path: Path) -> None:
    instructions = []
    for installed, running, statuses in (
        (dict.fromkeys(INSTALL_HINTS, True), True, ("Installed", "Running")),
        ({"kind": True}, False, ("Installed", "Optional", "Missing", "Not detected")),
    ):
        html = render_getting_started(installed, running, out_dir=tmp_path).read_text()
        checks = re.search(
            r"<details\b([^>]*)>\s*(<summary\b[^>]*>.*?</summary>)(.*?)</details>", html, re.S
        )
        assert checks and not re.search(r"\bopen\b", checks[1])
        assert "machine that built this page" in checks[2]
        visible = html[: checks.start()] + checks[2] + html[checks.end() :]
        for status in (*statuses, "Cluster Status"):
            assert status in checks[3] and status not in visible
        for hint in INSTALL_HINTS.values():
            assert hint in visible
        assert "Kubernetes (kind/k3d)" in visible and "make verify" in visible
        instructions.append(visible)
    assert instructions[0] == instructions[1]
