"""Recommendation lifecycle derives from the newest run containing the scenario."""

from __future__ import annotations

from testgrid.collect import Run, Scenario
from testgrid.recommendations import generate_recommendations, latest_scenario_statuses
from testgrid.render import _resolve_scenario_status

SID = "networking-ingress"


def _run(run_id: str, ts: str, status: str) -> Run:
    return Run(
        run_id=run_id,
        timestamp_utc=ts,
        scenarios=[Scenario(id=SID, name=SID, status=status, fail_stage="assert")],
    )


def _only(runs: list[Run], existing: list | None = None):  # type: ignore[no-untyped-def]
    recs = generate_recommendations(runs, existing=existing)
    assert len(recs) == 1
    return recs[0]


def test_fail_then_pass_is_fixed() -> None:
    """Old code kept a rec open forever when a later run passed
    (only 'absent from all runs' marked it fixed)."""
    runs = [
        _run("run-1", "2026-01-01T00:00:00Z", "FAIL"),
        _run("run-2", "2026-01-02T00:00:00Z", "PASS"),
    ]
    assert _only(runs).status == "fixed"


def test_fixed_then_failing_again_is_reopened() -> None:
    """Old code kept a persisted 'fixed' rec as 'fixed' even though the newest run fails."""
    first = _only([_run("run-1", "2026-01-01T00:00:00Z", "FAIL")])
    fixed = _only(
        [
            _run("run-1", "2026-01-01T00:00:00Z", "FAIL"),
            _run("run-2", "2026-01-02T00:00:00Z", "PASS"),
        ],
        [first],
    )
    assert fixed.status == "fixed"
    runs = [
        _run("run-1", "2026-01-01T00:00:00Z", "FAIL"),
        _run("run-2", "2026-01-02T00:00:00Z", "PASS"),
        _run("run-3", "2026-01-03T00:00:00Z", "FAIL"),
    ]
    reopened = _only(runs, [fixed])
    assert reopened.status == "open"
    assert reopened.created_at == first.created_at


def test_dismissed_stays_dismissed() -> None:
    """A dismissed rec must stay dismissed whether the newest run fails or passes."""
    base = _only([_run("run-1", "2026-01-01T00:00:00Z", "FAIL")])
    base.status = "dismissed"
    base.dismissed_reason = "won't fix"
    for newest in ("FAIL", "PASS"):
        runs = [
            _run("run-1", "2026-01-01T00:00:00Z", "FAIL"),
            _run("run-2", "2026-01-02T00:00:00Z", newest),
        ]
        rec = _only(runs, [base])
        assert rec.status == "dismissed"
        assert rec.dismissed_reason == "won't fix"


def test_non_verdict_newest_run_does_not_mark_fixed() -> None:
    """A newest INTERRUPTED/UNTESTED/SKIP run is not a verdict and must not mark a rec fixed."""
    for newest in ("INTERRUPTED", "UNTESTED", "SKIP"):
        runs = [
            _run("run-1", "2026-01-01T00:00:00Z", "FAIL"),
            _run("run-2", "2026-01-02T00:00:00Z", newest),
        ]
        assert _only(runs).status == "open", newest
        # Carry-forward path: rec persisted open, no FAIL left in any run.
        existing = _only([_run("run-1", "2026-01-01T00:00:00Z", "FAIL")])
        carried = generate_recommendations(
            [_run("run-2", "2026-01-02T00:00:00Z", newest)], existing=[existing]
        )
        assert carried[0].status == "open", newest


def test_runs_out_of_time_order_resolve_to_newest() -> None:
    """List order (sorted dir names: fix-run-* before run-*) must not decide 'latest'."""
    newer_pass = _run("fix-run-a", "2026-02-01T00:00:00Z", "PASS")
    older_fail = _run("run-b", "2026-01-01T00:00:00Z", "FAIL")
    # run-b sorts after fix-run-a in list order but is older.
    for runs in ([newer_pass, older_fail], [older_fail, newer_pass]):
        assert latest_scenario_statuses(runs) == {SID: "PASS"}
        assert _only(runs).status == "fixed"


def test_equal_timestamps_tie_break_by_run_id() -> None:
    """Equal timestamps resolve deterministically (by run_id), not by list order."""
    a = _run("run-a", "2026-01-01T00:00:00Z", "FAIL")
    b = _run("run-b", "2026-01-01T00:00:00Z", "PASS")
    assert latest_scenario_statuses([a, b]) == latest_scenario_statuses([b, a]) == {SID: "PASS"}


def test_support_matrix_status_uses_newest_run() -> None:
    """render._resolve_scenario_status took the last run in list order, not the newest in time."""
    newer = _run("fix-run-a", "2026-02-01T00:00:00Z", "PASS")
    older = _run("run-b", "2026-01-01T00:00:00Z", "FAIL")
    assert _resolve_scenario_status(SID, [newer, older]) == "PASS"
