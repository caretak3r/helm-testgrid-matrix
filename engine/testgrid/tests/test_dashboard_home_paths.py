"""Published dashboard content must not disclose build-host home directories."""

import json
from pathlib import Path

from testgrid.collect import Assertion, Run, Scenario
from testgrid.render import render_recommendations, render_run


def test_home_paths_scrubbed_from_public_run_and_recommendations(tmp_path: Path) -> None:
    artifacts = tmp_path / "artifacts"
    logs = artifacts / "logs"
    logs.mkdir(parents=True)
    source = logs / "assert-0-smoke.log"
    log = b'FAIL: open "/Users/build.user/scripts/check.sh"\r\n/home/ci-runner/app/log\r\n'
    source.write_bytes(log)
    notes = 'exec: "/Users/build.user/scripts/check.sh"\n/home/ci-runner/app/log <script>'
    scenario = Scenario(
        id="probe",
        status="FAIL",
        asserts=[Assertion(type="smoke", status="FAIL", notes=notes)],
        log_dir="/home/ci-runner/app/logs",
        artifact_dir=artifacts,
    )
    out = tmp_path / "dist"
    page = render_run(Run(run_id="run-1", scenarios=[scenario]), out)
    recs = render_recommendations(out, [{"status": "fixed", "detail": notes}])

    for path in out.rglob("*.html"):
        html = path.read_text(encoding="utf-8")
        assert "/Users/" not in html and "/home/" not in html
        assert "~/scripts/check.sh" in html and "~/app/log" in html
        assert "&lt;script&gt;" in html
    assert "<code>~/app/logs</code>" in page.read_text(encoding="utf-8")
    assert "exec:" in recs.read_text(encoding="utf-8")

    published = page.parent / "probe" / "artifacts" / "logs" / source.name
    assert published.read_bytes() == b'FAIL: open "~/scripts/check.sh"\r\n~/app/log\r\n'
    data = json.loads((page.parent / "run.json").read_text(encoding="utf-8"))
    assert data["scenarios"][0]["asserts"][0]["notes"] == (
        'exec: "~/scripts/check.sh"\n~/app/log <script>'
    )
    assert source.read_bytes() == log
    assert scenario.asserts[0].notes == notes


def test_nested_home_segments_and_tmp_paths_are_not_home_directories(tmp_path: Path) -> None:
    scenario = Scenario(
        id="probe",
        status="FAIL",
        log_dir="/tmp/home/ci/logs",
        fail_msg="see ./Users/example/log or reports/home/build/trace",
    )
    page = render_run(Run(run_id="run-1", scenarios=[scenario]), tmp_path)
    html = page.read_text(encoding="utf-8")
    assert "<code>/tmp/home/ci/logs</code>" in html
    assert scenario.fail_msg in html
