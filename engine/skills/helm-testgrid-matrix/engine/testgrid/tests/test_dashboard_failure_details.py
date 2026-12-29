"""Run page shows failure causes, assertion detail and unsupported intents; the
recommendations category filter offers every category the engine emits."""

import re
from pathlib import Path

import pytest

from testgrid.collect import Assertion, Run, Scenario, collect_run
from testgrid.render import render_recommendations, render_run

HOSTILE = "<script>alert(1)</script>"
REPORTS = Path(__file__).resolve().parents[3] / "examples/sample-product-chart/chart-test/reports"


def _html(tmp_path: Path, *scenarios: Scenario) -> str:
    return render_run(Run(run_id="r", scenarios=list(scenarios)), tmp_path).read_text()


def _failed() -> Scenario:
    return Scenario(
        id="gw-route",
        status="FAIL",
        asserts=[
            Assertion(type="smoke", status="PASS", name="ready"),
            Assertion(
                type="http-route-accepted",
                status="FAIL",
                name="route",
                depth_level="L3",
                detail={"reason": "host_not_matched", "output": HOSTILE},
            ),
        ],
    )


def test_failure_cause_shows_type_depth_and_escaped_detail(tmp_path: Path) -> None:
    html = _html(tmp_path, _failed())
    causes = html.split('class="failure-causes"')[1].split("</ul>")[0]

    assert "http-route-accepted" in causes
    assert "L3" in causes
    assert "host_not_matched" in causes
    assert HOSTILE not in html
    assert "&lt;script&gt;alert(1)&lt;/script&gt;" in causes


def test_assertion_row_shows_its_detail_only_where_it_exists(tmp_path: Path) -> None:
    rows = _html(tmp_path, _failed()).split('class="asserts"')[1].split("</ul>")[0].split("<li")
    ready, route = rows[1], rows[2]

    assert "<summary>detail</summary>" in route
    assert "host_not_matched" in route
    assert "<summary>detail</summary>" not in ready


def test_stage_only_failure_names_the_stage(tmp_path: Path) -> None:
    html = _html(tmp_path, Scenario(id="boot", status="FAIL", fail_stage="preinstall"))

    assert "Failure causes" in html
    assert "preinstall" in html.split('class="failure-causes"')[1]


def _scenario_with_log(tmp_path: Path, assertion: Assertion, log: str | None) -> Scenario:
    scenario = Scenario(id="chk", status="FAIL", asserts=[assertion])
    if log is not None:
        logs = tmp_path / "art" / "logs"
        logs.mkdir(parents=True)
        (logs / "assert-0-smoke.log").write_text(log)
        scenario.artifact_dir = tmp_path / "art"
    return scenario


@pytest.mark.parametrize(
    ("assertion", "log", "sentence"),
    [
        (
            Assertion(type="smoke", status="FAIL", name="ready", detail={"reason": "x"}),
            None,
            "The ready check failed. See the evidence below.",
        ),
        (
            Assertion(type="smoke", status="FAIL", name="ready", notes="exec: kubectl get pods"),
            None,
            "The ready check failed. See the evidence below.",
        ),
        (
            Assertion(type="smoke", status="FAIL", name="ready"),
            "pods are pending\nstill pending\n",
            "The ready check failed. See the evidence below.",
        ),
        (
            Assertion(type="smoke", status="FAIL", name="ready"),
            None,
            "The ready check failed. It recorded no output.",
        ),
        (
            Assertion(type="smoke", status="FAIL", name=HOSTILE, detail="boom"),
            None,
            "The &lt;script&gt;alert(1)&lt;/script&gt; check failed. See the evidence below.",
        ),
    ],
)
def test_cause_says_no_output_only_when_the_card_shows_none(
    tmp_path: Path, assertion: Assertion, log: str | None, sentence: str
) -> None:
    html = _html(tmp_path, _scenario_with_log(tmp_path, assertion, log))
    summary = html.split('class="error-summary"')[1].split("</div>")[0]

    assert sentence in summary
    assert HOSTILE not in html


def test_unsupported_intents_list_intent_and_escaped_reason(tmp_path: Path) -> None:
    gaps = {"gateway-api": f"no CRDs {HOSTILE}", "mesh": "not installed"}
    html = _html(tmp_path, Scenario(id="edge", status="SKIP", unsupported_intents=gaps))
    section = html.split('class="unsupported-intents"')[1].split("</ul>")[0]

    assert "<code>gateway-api</code>" in section
    assert "not installed" in section
    assert HOSTILE not in html
    assert "&lt;script&gt;" in section


def test_older_results_render_without_new_sections(tmp_path: Path) -> None:
    html = _html(
        tmp_path,
        Scenario(id="old", status="FAIL"),  # no stage, no failed assertion, no detail
        Scenario(id="ok", status="PASS", asserts=[Assertion(type="smoke", status="PASS")]),
    )

    assert "Failure causes" not in html
    assert "Unsupported intents" not in html
    assert "<summary>detail</summary>" not in html


@pytest.mark.skipif(not REPORTS.is_dir(), reason="sample reports not present")
@pytest.mark.parametrize("run_id", ["full-20261226", "full-20261228", "sealed-clean-1"])
def test_published_runs_render(tmp_path: Path, run_id: str) -> None:
    run = collect_run(REPORTS, run_id)
    html = render_run(run, tmp_path).read_text()

    assert run.scenarios
    assert "Unsupported intents" not in html


def _rec(category: str) -> dict[str, object]:
    return {
        "id": "rec-1",
        "scenario_id": "labels-on",
        "category": category,
        "severity": "medium",
        "title": "Policy finding",
        "detail": "d",
        "affected_objects": [],
        "status": "open",
        "run_refs": [],
        "fix_prompt": "",
        "dismissed_reason": "",
        "created_at": "2026-06-03T12:00:00+00:00",
        "updated_at": "2026-06-03T12:00:00+00:00",
    }


def test_policy_violation_is_a_filter_option_matching_its_card(tmp_path: Path) -> None:
    out = render_recommendations(tmp_path, recommendations=[_rec("policy-violation")])
    html = out.read_text(encoding="utf-8")
    select = html.split('id="rec-filter-category"')[1].split("</select>")[0]
    options = re.findall(r'<option value="([^"]*)"', select)

    # The filter script compares the option value with card.dataset.category.
    assert "policy-violation" in options
    assert 'data-category="policy-violation"' in html
    assert "category.value !== card.dataset.category" in html
