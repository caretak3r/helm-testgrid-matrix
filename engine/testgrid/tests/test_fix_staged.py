"""Staged fix loop (bead u1u.5): stage, gate, then promote; no direct writes to the live chart."""

from __future__ import annotations

import hashlib
import json
import os
import subprocess
from pathlib import Path
from typing import Any
from unittest.mock import patch

import pytest
from typer.testing import CliRunner

from helm_testgrid_matrix.commands import fix_cmd as fix_mod
from helm_testgrid_matrix.commands.fix_cmd import (
    APPROVAL_EXIT_CODE,
    _write_chart_file,
    apply_llm_suggestion,
    apply_staged_fix,
    fix_cmd,
    gate_staged_chart,
    stage_llm_suggestion,
)
from helm_testgrid_matrix.commands.test_cmd import _generate_fix_prompt_text
from helm_testgrid_matrix.main import app

DEPLOY = """\
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  template:
    spec:
      containers:
        - name: web
          image: nginx
"""


def _hostpath_deploy(extra: str = "") -> str:
    return DEPLOY + f"      volumes:\n        - name: h\n          hostPath: {{path: /}}\n{extra}"


def _fake_helm(args: list[str], **_: Any) -> subprocess.CompletedProcess[str]:
    """Stands in for helm: ``template`` concatenates templates/*.yaml, BROKEN fails it."""
    chart = Path(args[2])
    texts = [p.read_text() for p in sorted((chart / "templates").glob("*.yaml"))]
    if args[1] == "template" and any("BROKEN" in t for t in texts):
        return subprocess.CompletedProcess(args, 1, "", "Error: parse error")
    out = "\n---\n".join(texts) if args[1] == "template" else ""
    return subprocess.CompletedProcess(args, 0, out, "")


@pytest.fixture(autouse=True)
def fake_helm(monkeypatch: pytest.MonkeyPatch) -> None:
    # raising=False: the same tests must run (and fail) against code without the seam.
    monkeypatch.setattr(fix_mod, "_run_helm", _fake_helm, raising=False)


def _tree_hash(root: Path) -> str:
    h = hashlib.sha256()
    for p in sorted(root.rglob("*")):
        h.update(str(p.relative_to(root)).encode())
        if p.is_file():
            h.update(p.read_bytes())
    return h.hexdigest()


@pytest.fixture
def chart(tmp_path: Path) -> Path:
    c = tmp_path / "chart"
    (c / "templates").mkdir(parents=True)
    (c / "chart-test" / "asserts").mkdir(parents=True)
    (c / "Chart.yaml").write_text("name: x\nversion: 0.1.0\n")
    (c / "values.yaml").write_text("replicaCount: 1\n")
    (c / "templates" / "deploy.yaml").write_text(DEPLOY)
    return c


# ── end-to-end `fix` fixture ────────────────────────────────────────────────


class FixEnv:
    def __init__(self, tmp_path: Path, chart: Path) -> None:
        self.tmp = tmp_path
        self.chart = chart
        self.reports = tmp_path / "reports"
        fix_dir = self.reports / "fixes" / "rec-1"
        fix_dir.mkdir(parents=True)
        (fix_dir / ".fix-prompt.json").write_text(
            json.dumps(
                {
                    "recommendation_id": "rec-1",
                    "fix_prompt": "fix it",
                    "scenario_path": "labels-on",
                    "chart_path": "chart",
                }
            )
        )
        (self.reports / "recommendations.json").write_text(
            json.dumps({"recommendations": [{"id": "rec-1", "status": "open"}]})
        )
        scn = tmp_path / "chart-test" / "scenarios" / "capability"
        scn.mkdir(parents=True)
        (scn / "labels-on.yaml").write_text("id: labels-on\n")

    def run(self, llm_output: str, *, status: str = "PASS", **kwargs: Any) -> list[object]:
        """Run ``fix``; returns the rerun_scenario call list."""
        llm = self.tmp / "llm"
        out = self.tmp / "llm-out.txt"
        out.write_text(llm_output)
        llm.write_text(f"#!/bin/bash\ncat {out}\n")
        llm.chmod(0o755)
        with (
            patch.dict(os.environ, {"CTS_LLM_CMD": str(llm)}, clear=False),
            patch.object(fix_mod, "rerun_scenario", return_value=status) as rerun,
            patch.object(fix_mod, "rebuild_dashboard"),
        ):
            try:
                fix_cmd(
                    rec_id="rec-1",
                    reports_dir=str(self.reports),
                    project_dir=str(self.tmp),
                    **kwargs,
                )
            finally:
                self.reruns = list(rerun.call_args_list)
        return self.reruns

    def history(self) -> list[dict[str, Any]]:
        data = json.loads((self.reports / "fixes" / "rec-1" / "history.json").read_text())
        assert isinstance(data, list)
        return data


@pytest.fixture
def fixenv(tmp_path: Path, chart: Path) -> FixEnv:
    return FixEnv(tmp_path, chart)


def _two_files(second_body: str) -> str:
    return (
        "CHANGED FILE: templates/a.yaml\n"
        "kind: ConfigMap\nmetadata: {name: a}\n"
        f"CHANGED FILE: templates/b.yaml\n{second_body}"
    )


# ── 1. truncation atomicity ─────────────────────────────────────────────────


def test_truncated_second_file_leaves_live_chart_untouched(fixenv: FixEnv) -> None:
    before = _tree_hash(fixenv.chart)
    with pytest.raises(SystemExit) as exc:
        fixenv.run(_two_files("kind: Deployment\nspec: {{ BROKEN"))
    assert exc.value.code == 1
    assert _tree_hash(fixenv.chart) == before
    assert not (fixenv.chart / "templates" / "a.yaml").exists()
    assert fixenv.reruns == []


def test_rejected_second_path_writes_no_file(chart: Path) -> None:
    before = _tree_hash(chart)
    out = "CHANGED FILE: templates/a.yaml\nkey: v\nCHANGED FILE: root-evil.sh\necho x\n"
    with pytest.raises(ValueError, match="script-like"):
        apply_llm_suggestion(chart, out)
    assert _tree_hash(chart) == before


def test_complete_two_file_fix_is_promoted_whole(fixenv: FixEnv) -> None:
    reruns = fixenv.run(_two_files("kind: ConfigMap\nmetadata: {name: b}\n"))
    assert len(reruns) == 1
    assert (fixenv.chart / "templates" / "a.yaml").is_file()
    assert (fixenv.chart / "templates" / "b.yaml").is_file()


# ── 2. denylist ─────────────────────────────────────────────────────────────


def test_hostpath_fix_is_gated_out_and_recorded(fixenv: FixEnv) -> None:
    before = _tree_hash(fixenv.chart)
    with pytest.raises(SystemExit):
        fixenv.run("CHANGED FILE: templates/deploy.yaml\n" + _hostpath_deploy())
    assert _tree_hash(fixenv.chart) == before
    assert fixenv.reruns == []
    entry = fixenv.history()[-1]
    assert entry["re_run_status"] == "NOT_RUN"
    assert any("hostPath volume in Deployment/web" in v for v in entry["violations"])
    assert "hostPath" in entry["diff"]


def _render_pair(tmp_path: Path, base: str, new: str) -> list[str]:
    for name, text in (("base", base), ("new", new)):
        (tmp_path / name / "templates").mkdir(parents=True)
        (tmp_path / name / "templates" / "x.yaml").write_text(text)
    return gate_staged_chart(tmp_path / "new", tmp_path / "base")


@pytest.mark.parametrize(
    ("manifest", "construct"),
    [
        (
            DEPLOY.replace("    spec:\n", "    spec:\n      hostNetwork: true\n"),
            "hostNetwork: true",
        ),
        (DEPLOY.replace("    spec:\n", "    spec:\n      hostPID: true\n"), "hostPID: true"),
        (DEPLOY.replace("    spec:\n", "    spec:\n      hostIPC: true\n"), "hostIPC: true"),
        (
            DEPLOY.replace(
                "image: nginx", "image: nginx\n          securityContext: {privileged: true}"
            ),
            "securityContext.privileged: true",
        ),
        (
            "kind: ClusterRoleBinding\nmetadata: {name: b}\nroleRef: {name: cluster-admin}\n",
            "roleRef cluster-admin",
        ),
        (
            "kind: RoleBinding\nmetadata: {name: b}\nroleRef: {name: cluster-admin}\n",
            "roleRef cluster-admin",
        ),
        (_hostpath_deploy(), "hostPath volume"),
    ],
)
def test_each_new_denylisted_construct_is_a_violation(
    tmp_path: Path, manifest: str, construct: str
) -> None:
    violations = _render_pair(tmp_path, DEPLOY, manifest)
    assert len(violations) == 1
    assert construct in violations[0]


def test_construct_already_in_baseline_does_not_block(tmp_path: Path) -> None:
    assert _render_pair(tmp_path, _hostpath_deploy(), _hostpath_deploy()) == []


def test_helm_failure_on_staged_chart_is_a_violation(chart: Path, tmp_path: Path) -> None:
    staged = tmp_path / "staged"
    staged.mkdir()
    (staged / "templates").mkdir()
    (staged / "templates" / "x.yaml").write_text("{{ BROKEN")
    (violation,) = gate_staged_chart(staged, chart)
    assert violation.startswith("helm template failed")


# ── 3. baseline broken ──────────────────────────────────────────────────────


def test_broken_baseline_checks_lint_and_template_only(
    chart: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    (chart / "templates" / "deploy.yaml").write_text("{{ BROKEN")
    out = "CHANGED FILE: templates/deploy.yaml\n" + _hostpath_deploy()
    staged = apply_staged_fix(chart, out, chart.parent / "stage")
    # Denylist comparison is skipped, so promotion still happens.
    assert staged.status == "promoted"
    assert "hostPath" in (chart / "templates" / "deploy.yaml").read_text()
    assert "baseline render failed; denylist comparison skipped" in capsys.readouterr().out


# ── 4. --require-approval ───────────────────────────────────────────────────


@pytest.mark.parametrize("via_env", [False, True])
def test_require_approval_stops_with_exit_30(
    fixenv: FixEnv, monkeypatch: pytest.MonkeyPatch, via_env: bool
) -> None:
    if via_env:
        monkeypatch.setenv("CTS_FIX_REQUIRE_APPROVAL", "1")
    before = _tree_hash(fixenv.chart)
    with pytest.raises(SystemExit) as exc:
        fixenv.run("CHANGED FILE: values.yaml\nreplicaCount: 3\n", require_approval=not via_env)
    assert exc.value.code == APPROVAL_EXIT_CODE == 30
    assert _tree_hash(fixenv.chart) == before
    assert fixenv.reruns == []
    stage = fixenv.reports / "fixes" / "rec-1" / "fix-stage" / "attempt-1"
    assert (stage / "chart" / "values.yaml").read_text() == "replicaCount: 3\n"
    assert "+replicaCount: 3" in (stage / "fix.diff").read_text()


def test_fix_cli_lists_require_approval() -> None:
    result = CliRunner().invoke(app, ["fix", "--help"])
    assert result.exit_code == 0
    assert "--require-approval" in result.output


def test_second_attempt_gets_its_own_stage_dir(fixenv: FixEnv) -> None:
    fixenv.run("CHANGED FILE: values.yaml\nreplicaCount: 2\n")
    fixenv.run("CHANGED FILE: values.yaml\nreplicaCount: 3\n")
    base = fixenv.reports / "fixes" / "rec-1" / "fix-stage"
    assert sorted(p.name for p in base.iterdir()) == ["attempt-1", "attempt-2"]


# ── 5. resolved path allowlist from the staged root (bead dbd.4) ────────────


@pytest.mark.parametrize(
    ("rel", "message"),
    [
        ("templates/../crds/evil.yaml", "outside allowed chart template/values surface"),
        ("templates/../chart-test/asserts/evil.sh", "chart-test dir"),
        ("chart-test/asserts/evil.sh", "chart-test dir"),
        ("../escape.yaml", "escapes chart directory"),
        ("/etc/evil.yaml", "escapes chart directory"),
        ("templates/evil.sh", "script-like"),
    ],
)
def test_write_chart_file_rejects_traversal_and_denied_paths(
    chart: Path, rel: str, message: str
) -> None:
    before = _tree_hash(chart)
    with pytest.raises(ValueError, match=message):
        _write_chart_file(chart, rel, "x: 1\n")
    assert _tree_hash(chart) == before


def test_write_chart_file_error_keeps_the_raw_path(chart: Path) -> None:
    with pytest.raises(ValueError, match=r"Refusing to write templates/\.\./crds/evil\.yaml"):
        _write_chart_file(chart, "templates/../crds/evil.yaml", "x: 1\n")


def test_write_chart_file_returns_the_resolved_relative_path(chart: Path) -> None:
    rel = _write_chart_file(chart, "templates/sub/../x.yaml", "x: 1\n")
    assert rel == Path("templates/x.yaml")
    assert (chart / "templates" / "x.yaml").is_file()


def test_staging_rejects_assert_script_and_leaves_live_chart(chart: Path, tmp_path: Path) -> None:
    before = _tree_hash(chart)
    with pytest.raises(ValueError, match="chart-test dir"):
        stage_llm_suggestion(
            chart, "CHANGED FILE: chart-test/asserts/evil.sh\necho x\n", tmp_path / "s"
        )
    assert _tree_hash(chart) == before


def test_staging_never_writes_the_live_chart(chart: Path, tmp_path: Path) -> None:
    before = _tree_hash(chart)
    staged, _ = stage_llm_suggestion(
        chart, "CHANGED FILE: values.yaml\nreplicaCount: 9\n", tmp_path / "s"
    )
    assert _tree_hash(chart) == before
    assert (staged / "values.yaml").read_text() == "replicaCount: 9\n"


# ── 6. fence stripping ──────────────────────────────────────────────────────


def test_outer_code_fence_is_stripped_and_interior_fences_kept(chart: Path) -> None:
    out = (
        "CHANGED FILE: templates/n.yaml\n```yaml\na: 1\n# ```\n```\nb: 2\n```\n"
        "CHANGED FILE: values.yaml\n```\nreplicaCount: 2\n```\n"
    )
    apply_llm_suggestion(chart, out)
    assert (chart / "templates" / "n.yaml").read_text() == "a: 1\n# ```\n```\nb: 2\n"
    assert (chart / "values.yaml").read_text() == "replicaCount: 2\n"


def test_unfenced_and_half_fenced_content_is_written_verbatim(chart: Path) -> None:
    apply_llm_suggestion(chart, "CHANGED FILE: templates/n.yaml\n```yaml\na: 1\n")
    assert (chart / "templates" / "n.yaml").read_text() == "```yaml\na: 1\n"


# ── 7. new-file diff ────────────────────────────────────────────────────────


def test_new_file_is_in_the_returned_diff(chart: Path) -> None:
    diff = apply_llm_suggestion(chart, "CHANGED FILE: templates/new.yaml\nkind: ConfigMap\n")
    assert "--- /dev/null" in diff
    assert "+++ b/templates/new.yaml" in diff
    assert "+kind: ConfigMap" in diff


def test_changed_file_diff_shows_old_and_new_lines(chart: Path) -> None:
    diff = apply_llm_suggestion(chart, "CHANGED FILE: values.yaml\nreplicaCount: 2\n")
    assert "-replicaCount: 1" in diff
    assert "+replicaCount: 2" in diff


def test_history_entry_keeps_the_content_of_a_new_file(fixenv: FixEnv) -> None:
    fixenv.run("CHANGED FILE: templates/new.yaml\nkind: ConfigMap\n")
    assert "+kind: ConfigMap" in fixenv.history()[-1]["diff"]


# ── promotion ───────────────────────────────────────────────────────────────


def test_promotion_keeps_git_dir_and_removes_nothing_the_llm_kept(chart: Path) -> None:
    (chart / ".git").mkdir()
    (chart / ".git" / "HEAD").write_text("ref")
    apply_staged_fix(chart, "CHANGED FILE: values.yaml\nreplicaCount: 2\n", chart.parent / "s")
    assert (chart / ".git" / "HEAD").read_text() == "ref"
    assert (chart / "templates" / "deploy.yaml").read_text() == DEPLOY
    assert (chart / "values.yaml").read_text() == "replicaCount: 2\n"


def test_no_change_output_skips_staging_and_still_reruns(fixenv: FixEnv) -> None:
    reruns = fixenv.run("NO CHANGE\n")
    assert len(reruns) == 1
    assert not (fixenv.reports / "fixes" / "rec-1" / "fix-stage").exists()


# ── prompt evidence ─────────────────────────────────────────────────────────


def test_fix_prompt_embeds_fenced_result_tail(tmp_path: Path) -> None:
    result = tmp_path / "result.yaml"
    result.write_text("status: FAIL\n" + "".join(f"line{i}: x\n" for i in range(100)))
    text = _generate_fix_prompt_text("labels-on", result)
    assert "line99: x" in text
    assert "line10: x" not in text
    assert "untrusted" in text.lower()
    assert "Failure evidence" in text


def test_fix_prompt_without_result_has_no_evidence_section() -> None:
    assert "Failure evidence" not in _generate_fix_prompt_text("labels-on", None)
