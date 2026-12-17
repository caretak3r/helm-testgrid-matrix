"""A product-install failure with a pod-start cause is a chart fix, not a missing schema."""

from __future__ import annotations

from testgrid.collect import Assertion, Run, Scenario
from testgrid.recommendations import (
    _generate_fix_prompt,
    _generate_title,
    classify_failure,
    generate_recommendations,
)

SID = "minimal-default"
LOG = "/tmp/reports/run-1/agent-1/logs"


def _msg(cause: str | None) -> str:
    tail = f" (cause: {cause}; events: {LOG}/product-events.txt)" if cause else ""
    return f"helm install failed; see {LOG}/product-install.log{tail}"


def _scenario(
    cause: str | None,
    stage: str = "product-install",
    asserts: list[Assertion] | None = None,
) -> Scenario:
    return Scenario(
        id=SID,
        name=SID,
        status="FAIL",
        fail_stage=stage,
        fail_msg=_msg(cause),
        asserts=asserts or [],
    )


def _title(s: Scenario) -> str:
    return _generate_title(s, classify_failure(s), s.fail_stage)


def test_image_pull_backoff_is_chart_fix() -> None:
    cause = "pod web-0 container app is waiting: ImagePullBackOff"
    s = _scenario(cause)
    assert classify_failure(s) == "chart-fix"
    title = _title(s)
    assert SID in title
    assert cause in title
    assert "events:" not in title


def test_pod_name_matching_infra_keyword_is_not_infrastructure() -> None:
    s = _scenario("pod web-proxy-0 container app is waiting: ImagePullBackOff")
    assert classify_failure(s) == "chart-fix"


def test_unschedulable_is_chart_fix() -> None:
    cause = "pod web-0 is not scheduled: Unschedulable"
    s = _scenario(cause)
    assert classify_failure(s) == "chart-fix"
    assert cause in _title(s)


def test_product_install_without_cause_stays_schema_missing() -> None:
    s = _scenario(None)
    assert classify_failure(s) == "schema-missing"
    assert _title(s) == (f"No rule matched this failure in scenario '{SID}'. Read the assert log.")
    prompt = _generate_fix_prompt(s, "schema-missing", s.fail_stage, "chart")
    assert "No rule matched this failure" in prompt
    assert "schema" not in prompt.split("## Suggested Fix")[1].lower()


def test_other_stage_with_cause_text_is_unaffected() -> None:
    s = _scenario("pod web-0 container app is waiting: ImagePullBackOff", stage="preinstall")
    assert classify_failure(s) == "schema-missing"


def test_failing_assert_keeps_its_title() -> None:
    s = _scenario(None, stage="assert", asserts=[Assertion(type="labels-present", status="FAIL")])
    assert classify_failure(s) == "chart-fix"
    assert _generate_title(s, "chart-fix", "labels-present") == (
        f"Add missing labels to chart objects in scenario '{SID}'"
    )


def test_generate_recommendations_without_asserts() -> None:
    cause = "pod web-0 container app is waiting: ImagePullBackOff"
    run = Run(run_id="run-1", timestamp_utc="2026-01-01T00:00:00Z", scenarios=[_scenario(cause)])
    recs = generate_recommendations([run])
    assert len(recs) == 1
    assert recs[0].category == "chart-fix"
    assert recs[0].title == f"Product chart pods did not start in scenario '{SID}': {cause}"
