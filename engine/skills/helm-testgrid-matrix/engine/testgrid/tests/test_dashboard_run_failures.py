"""Run triage, fallback diagnostics and links to individual scenario records."""

import os
from html.parser import HTMLParser
from pathlib import Path

import pytest

from testgrid.collect import Assertion, Run, Scenario
from testgrid.render import render_run


class _RunText(HTMLParser):
    """Read text in the initial view, including summaries of closed disclosures."""

    def __init__(self) -> None:
        super().__init__()
        self.closed: list[bool] = []
        self.in_summary = False
        self.visible: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag == "details":
            self.closed.append("open" not in dict(attrs))
        elif tag == "summary":
            self.in_summary = True

    def handle_endtag(self, tag: str) -> None:
        if tag == "details":
            self.closed.pop()
        elif tag == "summary":
            self.in_summary = False

    def handle_data(self, data: str) -> None:
        if not any(self.closed[:-1] if self.in_summary else self.closed):
            self.visible.append(data.strip())


def test_passing_scenario_appears_once_before_opening_details(tmp_path: Path) -> None:
    scenario = Scenario(id="probe-ready", name="Probe readiness", status="PASS")
    html = render_run(Run(run_id="sample", scenarios=[scenario]), tmp_path).read_text()
    page = _RunText()
    page.feed(html)

    assert page.visible.count(scenario.id) == 1
    assert page.visible.count(scenario.name) == 1
    assert 'href="#probe-ready"' in html
    assert html.count('<details id="probe-ready"') == 1


def test_failure_link_leads_to_one_collapsed_log_and_explanation(tmp_path: Path) -> None:
    logs = tmp_path / "logs"
    logs.mkdir()
    notes = "exec: /Users/build/probe\nPASS: ready\nFAIL: expected <200>, got 503\ncleanup"
    (logs / "assert-0-smoke.log").write_text(notes)
    failed = Scenario(
        id="probe",
        status="FAIL",
        mechanisms=["addon:web"],
        asserts=[Assertion(type="smoke", name="check_http", status="FAIL", notes=notes)],
        artifact_dir=tmp_path,
        log_dir="/tmp/probe",
    )
    run = Run(run_id="sample", scenarios=[Scenario(id="a", status="PASS"), failed])
    html = render_run(run, tmp_path).read_text()
    assert html.index('data-filter="FAIL"') < html.index('data-filter="PASS"')
    assert html.index("<h2>Failures") < html.index("Mechanism coverage") < html.index("Scenarios<")
    failures = html.split('<section class="run-failures"', 1)[1].split("</section>", 1)[0]
    assert 'href="#probe"' in failures and 'href="#a"' not in failures
    assert "expected &lt;200&gt;, got 503" in failures and "exec:" not in failures
    assert '<tr data-status="PASS"' in html and '<tr data-status="FAIL"' in html
    card = html.split('<details id="probe"', 1)[1].split("</section>", 1)[0]
    assert card.index("Why it failed") < card.index("codeblock-error") < card.index("<dl>")
    assert "check_http:</strong> expected &lt;200&gt;, got 503" in card
    assert '<details class="codeblock-details codeblock-error">' in card
    assert card.count('data-log="full"') == card.count('class="copy-btn"') == 1
    assert card.count("exec: ~/probe") == card.count("<code>/tmp/probe</code>") == 1
    assert "/Users/" not in html


def test_aggregate_failure_prefers_failing_assert_over_newer_install(tmp_path: Path) -> None:
    logs = tmp_path / "logs"
    logs.mkdir()
    (logs / "assert-0-ready.log").write_text("PASS: ready")
    failed = logs / "assert-1-labels.log"
    failed.write_text("FAIL: missing app label")
    os.utime(failed, (1, 1))
    (logs / "product-install.log").write_text("STATUS: deployed")
    scenario = Scenario(
        id="broken",
        status="FAIL",
        fail_msg="result.yaml had parse errors; status from aggregate",
        artifact_dir=tmp_path,
    )
    html = render_run(Run(run_id="sample", scenarios=[scenario]), tmp_path).read_text()
    assert "labels:</strong> missing app label" in html
    assert 'href="broken/artifacts/logs/assert-1-labels.log"' in html
    assert "STATUS: deployed" not in html


def test_duplicate_records_keep_the_catalog_target_and_separate_errors(tmp_path: Path) -> None:
    run = Run(
        run_id="sample",
        scenarios=[
            Scenario(id="probe", status="FAIL", fail_msg="Connection refused"),
            Scenario(id="probe", status="FAIL", fail_msg="Timeout"),
            Scenario(id="probe--previous-1", status="PASS"),
        ],
    )
    html = render_run(run, tmp_path).read_text()
    assert html.count('<details id="probe"') == 1
    assert html.count('href="#probe--previous-1-"') == 2
    old, current = html.split('<details id="probe--previous-1-"')[1].split('<details id="probe"')
    assert "Connection refused" in old and "Timeout" not in old
    assert "Timeout" in current and "Connection refused" not in current
    assert old.count("codeblock-error") == current.count("codeblock-error") == 1


def test_missing_evidence_and_empty_runs_offer_next_steps(tmp_path: Path) -> None:
    run = Run(run_id="sample", scenarios=[Scenario(id="probe", status="FAIL")])
    html = render_run(run, tmp_path).read_text()
    assert "No cause was recorded. Check the runner output." in html
    assert "codeblock-error" not in html
    run.scenarios[0].status = "UNTESTED"
    html = render_run(run, tmp_path).read_text()
    assert "No failures recorded" in html and "Check coverage across runs" in html
    run.scenarios.clear()
    html = render_run(run, tmp_path).read_text()
    assert "0 scenarios in this run" in html and "Choose another run" in html
    assert 'data-filter="' not in html


@pytest.mark.parametrize("notes", [False, True], ids=["no-notes", "notes"])
@pytest.mark.parametrize("stage", ["", "install"], ids=["no-stage", "stage"])
@pytest.mark.parametrize("failed_assert", [False, True], ids=["no-assert", "failed-assert"])
def test_no_cause_line_never_contradicts_recorded_causes(
    tmp_path: Path, notes: bool, stage: str, failed_assert: bool
) -> None:
    scenario = Scenario(
        id="probe",
        status="FAIL",
        fail_stage=stage,
        fail_msg="connection refused" if notes else "",
        asserts=[Assertion(type="smoke", name="check_http", status="FAIL")]
        if failed_assert
        else [],
    )
    html = render_run(Run(run_id="sample", scenarios=[scenario]), tmp_path).read_text()
    card = html.split('<details id="probe"', 1)[1]
    nothing_recorded = not (notes or stage or failed_assert)
    assert ("No cause was recorded" in html) == nothing_recorded
    assert ("Failure causes" in card) == bool(stage or failed_assert)
