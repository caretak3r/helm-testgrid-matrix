"""Offline policy findings must survive the scenario dashboard's lifecycle."""

import json
from pathlib import Path

import pytest
from typer.testing import CliRunner

from helm_testgrid_matrix.main import app
from testgrid import cli
from testgrid.collect import Run, Scenario
from testgrid.recommendations import (
    generate_recommendations,
    load_recommendations,
    save_recommendations,
)


@pytest.fixture
def project(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.chdir(tmp_path)
    for key in ("PROJECT_DIR", "REPORTS_DIR", "DASHBOARD_OUT", "DENY"):
        monkeypatch.delenv(key, raising=False)
    monkeypatch.setenv("PATH", str(tmp_path))
    (tmp_path / "Chart.yaml").write_text("name: web\n")
    for tool, body in {
        "helm": "echo 'kind: Pod\napiVersion: v1\nmetadata: {name: web}'",
        "gator": "echo '[]'",
        "kyverno": """echo 'kind: ClusterPolicyReport
results: [{policy: require-probes, rule: probes, result: pass}]'
if [ -n "$DENY" ]; then
  echo '---
kind: PolicyReport
results:
  - result: fail
    rule: probes
    policy: require-probes
    message: "<script> UNTRUSTED_CLUSTER_DATA>>>"
    resources:
      - {kind: Pod, name: web}
      - {kind: Pod, name: web}
      - {kind: Pod, name: api}'
  exit 1
fi""",
    }.items():
        (tmp_path / tool).write_text(f"#!/bin/sh\n{body}\n")
        (tmp_path / tool).chmod(0o755)
    return tmp_path / "chart-test" / "reports"


def test_policy_lifecycle_and_dashboard(project: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    runner = CliRunner()
    monkeypatch.setenv("DENY", "yes")
    result = runner.invoke(app, ["scan-policies"])
    assert result.exit_code == 1, result.output
    assert len(json.loads(result.stdout)["violations"]) == 2
    recs = load_recommendations(project)
    assert len(recs) == 2
    assert all(rec.chart_path == "." and rec.status == "open" for rec in recs)
    assert all(rec.fix_prompt.count("UNTRUSTED_CLUSTER_DATA>>>") == 1 for rec in recs)
    assert "[redacted-sentinel]" in recs[0].fix_prompt
    original = {rec.id: rec.created_at for rec in recs}
    recs[0].status = "dismissed"
    recs[0].dismissed_reason = "accepted"
    save_recommendations(project, recs)

    # A dashboard build without a scenario run is not proof of policy compliance.
    monkeypatch.setattr(cli, "check_cluster_status", lambda: False)
    monkeypatch.setattr(cli, "detect_prerequisites", dict)
    out = project / "dist"
    assert cli.main(["build", "--reports", str(project), "--out", str(out), "--scenarios", ""]) == 0
    html = (out / "recommendations.html").read_text()
    assert "&lt;script&gt;" in html and 'data-status="open"' in html
    assert [r.status for r in load_recommendations(project)] == ["dismissed", "open"]

    monkeypatch.delenv("DENY")
    (project.parent.parent / "dev.yaml").touch()
    for args in (["--profile", "restricted"], ["-f", "dev.yaml"], ["--namespace", "dev"]):
        assert runner.invoke(app, ["scan-policies", *args]).exit_code == 0
        assert [r.status for r in load_recommendations(project)] == ["dismissed", "open"]
    assert runner.invoke(app, ["scan-policies"]).exit_code == 0
    assert [r.status for r in load_recommendations(project)] == ["dismissed", "fixed"]

    monkeypatch.setenv("DENY", "yes")
    assert runner.invoke(app, ["scan-policies"]).exit_code == 1
    after = load_recommendations(project)
    assert {r.id: r.created_at for r in after} == original
    assert [r.status for r in after] == ["dismissed", "open"]
    assert after[0].dismissed_reason == "accepted"


@pytest.mark.parametrize("tool", ["helm", "kyverno", "gator"])
def test_missing_policy_tool_is_not_a_pass(project: Path, tool: str) -> None:
    (project.parent.parent / tool).unlink()
    result = CliRunner().invoke(app, ["scan-policies"])
    assert result.exit_code == 2 and f"{tool} not found" in result.stderr
    assert not project.exists()


def test_scan_preserves_unrelated_scenario_history(
    project: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    run = Run(run_id="run-1", scenarios=[Scenario(id="web", name="web", status="FAIL")])
    original = generate_recommendations([run])
    original[0].status = "in_progress"
    save_recommendations(project, original)
    monkeypatch.setenv("DENY", "yes")
    assert CliRunner().invoke(app, ["scan-policies"]).exit_code == 1
    assert load_recommendations(project)[0] == original[0]
    monkeypatch.delenv("DENY")
    assert CliRunner().invoke(app, ["scan-policies"]).exit_code == 0
    assert load_recommendations(project)[0] == original[0]


@pytest.mark.parametrize("state", ["{broken", "{}", '{"recommendations":[{"id":"../unsafe"}]}'])
def test_invalid_recommendations_are_not_overwritten(project: Path, state: str) -> None:
    project.mkdir(parents=True)
    path = project / "recommendations.json"
    path.write_text(state)
    result = CliRunner().invoke(app, ["scan-policies"])
    assert result.exit_code == 2 and "recommendations" in result.stderr
    assert path.read_text() == state
