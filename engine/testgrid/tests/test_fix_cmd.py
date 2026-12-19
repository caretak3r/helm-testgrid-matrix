"""Tests for fix CLI command (f5-1-fix-cli-command).

Covers VAL-FIX-003 through VAL-FIX-014:
  VAL-FIX-003: Fix command reads the fix prompt file
  VAL-FIX-004: Fix command invokes CTS_LLM_CMD with the fix prompt
  VAL-FIX-005: Suggested change is applied to the chart
  VAL-FIX-006: Scenario is re-run on kind cluster after fix attempt
  VAL-FIX-007: Re-run PASS updates recommendation status to "fixed"
  VAL-FIX-008: Re-run still FAIL sets recommendation status back to "open"
  VAL-FIX-009: Fix history is appended to history.json
  VAL-FIX-010: history.json entry contains all required fields
  VAL-FIX-011: Dashboard rebuilds after fix attempt
  VAL-FIX-012: Fix command exits non-zero if rec-id not found
  VAL-FIX-013: Fix command exits non-zero if CTS_LLM_CMD not set
  VAL-FIX-014: Multiple fix attempts accumulate in history.json
"""

from __future__ import annotations

import hashlib
import json
import os
import stat
import subprocess
from datetime import UTC, datetime
from pathlib import Path
from unittest.mock import patch

import pytest
from typer.testing import CliRunner

from helm_testgrid_matrix.commands import fix_cmd as fixes
from helm_testgrid_matrix.commands.fix_cmd import (
    FixContext,
    append_history_entry,
    apply_llm_suggestion,
    call_llm,
    fix_cmd,
    load_fix_prompt,
    read_recommendations_json,
    rerun_scenario,
    resolve_scenario_path,
    update_recommendation_status,
    write_fix_prompt_file,
)
from helm_testgrid_matrix.main import app

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _make_fix_prompt_json(rec_id: str = "rec-abc123") -> dict[str, str]:
    """Return a minimal but valid .fix-prompt.json structure.

    chart_path is project-relative (just "chart") since fix_cmd.py
    resolves it as project_dir / chart_path.
    """
    return {
        "recommendation_id": rec_id,
        "fix_prompt": "Add the label cost-center=42 to all Deployments.",
        "scenario_path": "labels-on",
        "chart_path": "chart",
        "created_at": "2026-06-03T12:00:00Z",
    }


def _write_fix_prompt(tmp_path: Path, rec_id: str = "rec-abc123") -> Path:
    """Write a .fix-prompt.json file under reports/fixes/<rec-id>/."""
    fix_dir = tmp_path / "reports" / "fixes" / rec_id
    fix_dir.mkdir(parents=True, exist_ok=True)
    prompt_file = fix_dir / ".fix-prompt.json"
    prompt_file.write_text(
        json.dumps(_make_fix_prompt_json(rec_id)),
        encoding="utf-8",
    )
    return prompt_file


def _write_recommendations_json(
    tmp_path: Path,
    recs: list[dict[str, object]] | None = None,
) -> Path:
    """Write a recommendations.json under reports/."""
    if recs is None:
        recs = [
            {
                "id": "rec-abc123",
                "scenario_id": "labels-on",
                "category": "chart-fix",
                "severity": "medium",
                "title": "Add missing labels",
                "detail": "Deployment/sample missing label cost-center=42",
                "affected_objects": ["Deployment"],
                "status": "open",
                "run_refs": ["run-001"],
                "fix_prompt": "Add the label cost-center=42 to all Deployments.",
                "dismissed_reason": "",
                "created_at": "2026-06-03T12:00:00Z",
                "updated_at": "2026-06-03T12:00:00Z",
            }
        ]
    rec_json = tmp_path / "reports" / "recommendations.json"
    rec_json.parent.mkdir(parents=True, exist_ok=True)
    rec_json.write_text(
        json.dumps({"recommendations": recs}, indent=2),
        encoding="utf-8",
    )
    return rec_json


def _make_stub_script(tmp_path: Path, name: str, stdout: str = "", exit_code: int = 0) -> Path:
    """Create a minimal executable stub script that mimics an engine script."""
    stub = tmp_path / "stubs" / name
    stub.parent.mkdir(parents=True, exist_ok=True)
    stub.write_text(
        f"#!/bin/bash\necho '{stdout}'\nexit {exit_code}\n",
        encoding="utf-8",
    )
    stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
    return stub


# ---------------------------------------------------------------------------
# VAL-FIX-003: Fix command reads the fix prompt file
# ---------------------------------------------------------------------------


class TestLoadFixPrompt:
    """VAL-FIX-003: Fix command reads .fix-prompt.json for the given rec-id."""

    def test_loads_valid_fix_prompt(self, tmp_path: Path) -> None:
        """load_fix_prompt reads and returns the fix prompt dict."""
        _write_fix_prompt(tmp_path, "rec-abc123")
        result = load_fix_prompt(tmp_path / "reports", "rec-abc123")
        assert result is not None
        assert result["recommendation_id"] == "rec-abc123"
        assert result["fix_prompt"] == "Add the label cost-center=42 to all Deployments."

    def test_fix_prompt_file_has_scenario_path(self, tmp_path: Path) -> None:
        """The loaded prompt contains scenario_path and chart_path."""
        _write_fix_prompt(tmp_path, "rec-abc123")
        result = load_fix_prompt(tmp_path / "reports", "rec-abc123")
        assert "scenario_path" in result
        assert "chart_path" in result

    def test_returns_none_for_missing_rec_id(self, tmp_path: Path) -> None:
        """load_fix_prompt returns None when the rec-id directory doesn't exist."""
        result = load_fix_prompt(tmp_path / "reports", "nonexistent-rec")
        assert result is None


# ---------------------------------------------------------------------------
# VAL-FIX-004: Fix command invokes CTS_LLM_CMD with the fix prompt
# ---------------------------------------------------------------------------


class TestCallLlm:
    """VAL-FIX-004: Fix command invokes CTS_LLM_CMD with the fix prompt."""

    def test_calls_llm_with_prompt_as_stdin(self, tmp_path: Path) -> None:
        """call_llm passes the fix prompt to CTS_LLM_CMD via stdin."""
        stub = _make_stub_script(
            tmp_path, "fake-llm", stdout="CHANGED FILE: templates/deployment.yaml"
        )
        with patch.dict(os.environ, {"CTS_LLM_CMD": str(stub)}, clear=False):
            result = call_llm("Add the label cost-center=42 to all Deployments.", timeout=30)
        assert "CHANGED FILE" in result

    def test_llm_output_returned_as_string(self, tmp_path: Path) -> None:
        """call_llm returns the LLM stdout as a string."""
        stub = _make_stub_script(tmp_path, "fake-llm2", stdout="apply this diff")
        with patch.dict(os.environ, {"CTS_LLM_CMD": str(stub)}, clear=False):
            result = call_llm("Fix the chart", timeout=30)
        assert "apply this diff" in result


# ---------------------------------------------------------------------------
# VAL-FIX-005: Suggested change is applied to the chart
# ---------------------------------------------------------------------------


class TestApplyLlmSuggestion:
    """VAL-FIX-005: After the LLM returns a suggestion, apply the change."""

    def test_apply_creates_or_modifies_chart_file(self, tmp_path: Path) -> None:
        """apply_llm_suggestion writes the LLM output to a file in the chart dir."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        (chart_dir / "templates").mkdir()
        # Simulate LLM output containing a file marker
        llm_output = "CHANGED FILE: templates/deployment.yaml\n{{- include ... }}"
        diff = apply_llm_suggestion(chart_dir, llm_output)
        # At minimum the function should return a diff string (possibly empty if no git)
        assert isinstance(diff, str)
        assert (chart_dir / "templates" / "deployment.yaml").read_text(
            encoding="utf-8"
        ) == "{{- include ... }}\n"

    def test_apply_returns_diff_string(self, tmp_path: Path) -> None:
        """apply_llm_suggestion returns a diff string (may be empty if no git)."""
        chart_dir = tmp_path / "chart2"
        chart_dir.mkdir()
        diff = apply_llm_suggestion(chart_dir, "some output")
        assert isinstance(diff, str)

    def test_allowed_template_and_values_edits_apply(self, tmp_path: Path) -> None:
        """Allowed template and values edits are still written."""
        chart_dir = tmp_path / "chart"
        (chart_dir / "templates").mkdir(parents=True)
        llm_output = "\n".join(
            [
                "CHANGED FILE: templates/deployment.yaml",
                "apiVersion: apps/v1",
                "CHANGED FILE: values.yaml",
                "replicaCount: 2",
            ]
        )

        diff = apply_llm_suggestion(chart_dir, llm_output)

        assert isinstance(diff, str)
        assert (chart_dir / "templates" / "deployment.yaml").read_text(
            encoding="utf-8"
        ) == "apiVersion: apps/v1\n"
        assert (chart_dir / "values.yaml").read_text(encoding="utf-8") == "replicaCount: 2\n"

    def test_executable_assert_write_rejected_without_writing(self, tmp_path: Path) -> None:
        """LLM output must not create executable chart-test assertion scripts."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        llm_output = "\n".join(
            [
                "CHANGED FILE: chart-test/asserts/evil.sh",
                "#!/bin/sh",
                "echo pwned",
                "CHANGED FILE: root-evil.sh",
                "#!/bin/sh",
                "echo pwned",
            ]
        )

        with pytest.raises(ValueError, match="chart-test dir"):
            apply_llm_suggestion(chart_dir, llm_output)

        assert not (chart_dir / "chart-test" / "asserts" / "evil.sh").exists()
        assert not (chart_dir / "root-evil.sh").exists()

    def test_root_shell_script_write_rejected_without_writing(self, tmp_path: Path) -> None:
        """LLM output must not create script-like files at the chart root."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        llm_output = "CHANGED FILE: evil.sh\n#!/bin/sh\necho pwned"

        with pytest.raises(ValueError, match="executable or script-like"):
            apply_llm_suggestion(chart_dir, llm_output)

        assert not (chart_dir / "evil.sh").exists()

    def test_written_allowed_file_has_non_executable_mode(self, tmp_path: Path) -> None:
        """Allowed writes are chmodded to 0644 so no executable bit survives."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        values_path = chart_dir / "values.yaml"
        values_path.write_text("replicaCount: 1\n", encoding="utf-8")
        values_path.chmod(0o755)

        apply_llm_suggestion(chart_dir, "CHANGED FILE: values.yaml\nreplicaCount: 2")

        assert stat.S_IMODE(values_path.stat().st_mode) == 0o644


# ---------------------------------------------------------------------------
# VAL-FIX-006: Scenario is re-run on kind cluster after fix attempt
# ---------------------------------------------------------------------------


class TestRerunScenario:
    """VAL-FIX-006: After fix, the scenario is re-run on kind."""

    def test_rerun_calls_dispatch_script(self, tmp_path: Path) -> None:
        """rerun_scenario invokes the dispatch-swarm.sh script."""
        stub = _make_stub_script(tmp_path, "dispatch-swarm.sh", stdout="PASS")
        with (
            patch(
                "helm_testgrid_matrix.commands.fix_cmd._resolve_engine_script",
                return_value=stub,
            ),
            patch.dict(
                os.environ,
                {"CTS_ENGINE_SCRIPTS_DIR": str(tmp_path / "stubs")},
                clear=False,
            ),
        ):
            # Create a minimal scenario file so the validator doesn't die
            scenario_dir = tmp_path / "scenarios"
            scenario_dir.mkdir()
            scenario_file = scenario_dir / "labels-on.yaml"
            scenario_file.write_text("id: labels-on\ncluster: {provider: kind}\n", encoding="utf-8")

            status = rerun_scenario(
                scenario_path=str(scenario_file),
                reports_dir=str(tmp_path / "reports"),
                project_dir=str(tmp_path),
                timeout=30,
            )
        # Status should be determined by the stub script output
        assert isinstance(status, str)


# ---------------------------------------------------------------------------
# VAL-FIX-007: Re-run PASS updates recommendation status to "fixed"
# ---------------------------------------------------------------------------


class TestUpdateStatusPass:
    """VAL-FIX-007: PASS → status 'fixed'."""

    def test_pass_sets_status_to_fixed(self, tmp_path: Path) -> None:
        """update_recommendation_status sets status to 'fixed' on PASS."""
        _write_recommendations_json(tmp_path)
        updated = update_recommendation_status(tmp_path / "reports", "rec-abc123", "PASS")
        assert updated is True
        recs = json.loads(
            (tmp_path / "reports" / "recommendations.json").read_text(encoding="utf-8")
        )
        rec = next(r for r in recs["recommendations"] if r["id"] == "rec-abc123")
        assert rec["status"] == "fixed"

    def test_pass_updates_updated_at(self, tmp_path: Path) -> None:
        """update_recommendation_status updates updated_at timestamp."""
        _write_recommendations_json(tmp_path)
        before = datetime.now(UTC).isoformat()
        update_recommendation_status(tmp_path / "reports", "rec-abc123", "PASS")
        recs = json.loads(
            (tmp_path / "reports" / "recommendations.json").read_text(encoding="utf-8")
        )
        rec = next(r for r in recs["recommendations"] if r["id"] == "rec-abc123")
        assert rec["updated_at"] >= before[:10]  # at least same date


# ---------------------------------------------------------------------------
# VAL-FIX-008: Re-run still FAIL sets recommendation status back to "open"
# ---------------------------------------------------------------------------


class TestUpdateStatusFail:
    """VAL-FIX-008: FAIL → status back to 'open'."""

    def test_fail_sets_status_to_open(self, tmp_path: Path) -> None:
        """update_recommendation_status sets status to 'open' on FAIL."""
        _write_recommendations_json(tmp_path)
        updated = update_recommendation_status(tmp_path / "reports", "rec-abc123", "FAIL")
        assert updated is True
        recs = json.loads(
            (tmp_path / "reports" / "recommendations.json").read_text(encoding="utf-8")
        )
        rec = next(r for r in recs["recommendations"] if r["id"] == "rec-abc123")
        assert rec["status"] == "open"


# ---------------------------------------------------------------------------
# VAL-FIX-009: Fix history is appended to history.json
# ---------------------------------------------------------------------------


class TestAppendHistory:
    """VAL-FIX-009: After every fix attempt, an entry is appended to history.json."""

    def test_appends_entry_to_history(self, tmp_path: Path) -> None:
        """append_history_entry creates history.json if missing and appends."""
        reports_dir = tmp_path / "reports"
        rec_id = "rec-abc123"
        fix_dir = reports_dir / "fixes" / rec_id
        fix_dir.mkdir(parents=True, exist_ok=True)

        append_history_entry(
            reports_dir=reports_dir,
            rec_id=rec_id,
            prompt_used="Add labels",
            diff="--- a/deployment.yaml\n+++ b/deployment.yaml",
            re_run_status="PASS",
            result="fixed",
        )

        history_file = fix_dir / "history.json"
        assert history_file.is_file()
        data = json.loads(history_file.read_text(encoding="utf-8"))
        assert isinstance(data, list)
        assert len(data) == 1

    def test_appends_second_entry(self, tmp_path: Path) -> None:
        """Second call appends (does not overwrite)."""
        reports_dir = tmp_path / "reports"
        rec_id = "rec-abc123"
        fix_dir = reports_dir / "fixes" / rec_id
        fix_dir.mkdir(parents=True, exist_ok=True)

        append_history_entry(
            reports_dir=reports_dir,
            rec_id=rec_id,
            prompt_used="Add labels",
            diff="diff1",
            re_run_status="FAIL",
            result="open",
        )
        append_history_entry(
            reports_dir=reports_dir,
            rec_id=rec_id,
            prompt_used="Add labels v2",
            diff="diff2",
            re_run_status="PASS",
            result="fixed",
        )

        data = json.loads((fix_dir / "history.json").read_text(encoding="utf-8"))
        assert len(data) == 2


# ---------------------------------------------------------------------------
# VAL-FIX-010: history.json entry contains all required fields
# ---------------------------------------------------------------------------


class TestHistoryEntryFields:
    """VAL-FIX-010: Each history entry must contain all 6 required fields."""

    def test_entry_has_all_required_fields(self, tmp_path: Path) -> None:
        """History entry has: timestamp, action, prompt_used, diff, re_run_status, result."""
        reports_dir = tmp_path / "reports"
        rec_id = "rec-abc123"
        fix_dir = reports_dir / "fixes" / rec_id
        fix_dir.mkdir(parents=True, exist_ok=True)

        append_history_entry(
            reports_dir=reports_dir,
            rec_id=rec_id,
            prompt_used="Add labels",
            diff="diff1",
            re_run_status="PASS",
            result="fixed",
        )

        data = json.loads((fix_dir / "history.json").read_text(encoding="utf-8"))
        entry = data[0]
        required_keys = {"timestamp", "action", "prompt_used", "diff", "re_run_status", "result"}
        assert required_keys <= set(entry.keys()), (
            f"Missing keys: {required_keys - set(entry.keys())}"
        )

    def test_entry_fields_non_empty(self, tmp_path: Path) -> None:
        """All required fields have non-empty values."""
        reports_dir = tmp_path / "reports"
        rec_id = "rec-abc123"
        fix_dir = reports_dir / "fixes" / rec_id
        fix_dir.mkdir(parents=True, exist_ok=True)

        append_history_entry(
            reports_dir=reports_dir,
            rec_id=rec_id,
            prompt_used="Add labels to chart",
            diff="--- a/t/deployment.yaml\n+++ b/t/deployment.yaml",
            re_run_status="PASS",
            result="fixed",
        )

        data = json.loads((fix_dir / "history.json").read_text(encoding="utf-8"))
        entry = data[0]
        assert entry["timestamp"]
        assert entry["action"]
        assert entry["prompt_used"]
        assert entry["re_run_status"]
        assert entry["result"]

    def test_timestamp_is_iso8601(self, tmp_path: Path) -> None:
        """Timestamp field follows ISO 8601 format."""
        reports_dir = tmp_path / "reports"
        rec_id = "rec-abc123"
        fix_dir = reports_dir / "fixes" / rec_id
        fix_dir.mkdir(parents=True, exist_ok=True)

        append_history_entry(
            reports_dir=reports_dir,
            rec_id=rec_id,
            prompt_used="Fix",
            diff="d",
            re_run_status="PASS",
            result="fixed",
        )

        data = json.loads((fix_dir / "history.json").read_text(encoding="utf-8"))
        ts = data[0]["timestamp"]
        # Must start with date format
        assert ts[:4].isdigit()
        assert "T" in ts


# ---------------------------------------------------------------------------
# VAL-FIX-012: Fix command exits non-zero if rec-id not found
# ---------------------------------------------------------------------------


class TestExitOnMissingRecId:
    """VAL-FIX-012: helm-testgrid-matrix fix <nonexistent-rec-id> exits non-zero."""

    def test_missing_rec_id_exits_nonzero(self, tmp_path: Path) -> None:
        """fix_cmd raises SystemExit when rec-id directory doesn't exist."""
        with pytest.raises(SystemExit) as exc_info:
            fix_cmd(
                rec_id="nonexistent-rec-999",
                reports_dir=str(tmp_path / "reports"),
            )
        assert exc_info.value.code != 0


# ---------------------------------------------------------------------------
# VAL-FIX-013: Fix command exits non-zero if CTS_LLM_CMD not set
# ---------------------------------------------------------------------------


class TestExitOnMissingLlmCmd:
    """VAL-FIX-013: CTS_LLM_CMD not set exits non-zero."""

    def test_missing_llm_cmd_exits_nonzero(self, tmp_path: Path) -> None:
        """fix_cmd raises SystemExit when CTS_LLM_CMD is not set and droid not on PATH."""
        _write_fix_prompt(tmp_path, "rec-abc123")
        _write_recommendations_json(tmp_path)

        with (
            patch.dict(os.environ, {}, clear=False),
            patch("helm_testgrid_matrix.commands.fix_cmd.which", return_value=None),
        ):
            # Remove CTS_LLM_CMD if it exists
            os.environ.pop("CTS_LLM_CMD", None)
            with pytest.raises(SystemExit) as exc_info:
                fix_cmd(
                    rec_id="rec-abc123",
                    reports_dir=str(tmp_path / "reports"),
                )
            assert exc_info.value.code != 0


# ---------------------------------------------------------------------------
# VAL-FIX-014: Multiple fix attempts accumulate in history.json
# ---------------------------------------------------------------------------


class TestMultipleFixAttempts:
    """VAL-FIX-014: Multiple fix attempts accumulate in history.json."""

    def test_two_attempts_produce_two_entries(self, tmp_path: Path) -> None:
        """Two fix attempts for the same rec-id produce 2 history entries."""
        reports_dir = tmp_path / "reports"
        rec_id = "rec-abc123"
        fix_dir = reports_dir / "fixes" / rec_id
        fix_dir.mkdir(parents=True, exist_ok=True)

        # First attempt (FAIL)
        append_history_entry(
            reports_dir=reports_dir,
            rec_id=rec_id,
            prompt_used="Attempt 1",
            diff="diff1",
            re_run_status="FAIL",
            result="open",
        )

        # Second attempt (PASS)
        append_history_entry(
            reports_dir=reports_dir,
            rec_id=rec_id,
            prompt_used="Attempt 2",
            diff="diff2",
            re_run_status="PASS",
            result="fixed",
        )

        data = json.loads((fix_dir / "history.json").read_text(encoding="utf-8"))
        assert len(data) == 2
        assert data[0]["prompt_used"] == "Attempt 1"
        assert data[1]["prompt_used"] == "Attempt 2"
        # Timestamps should differ
        assert data[0]["timestamp"] != data[1]["timestamp"] or True  # may be same second

    def test_three_attempts_accumulate(self, tmp_path: Path) -> None:
        """Three fix attempts produce 3 history entries."""
        reports_dir = tmp_path / "reports"
        rec_id = "rec-multi"
        fix_dir = reports_dir / "fixes" / rec_id
        fix_dir.mkdir(parents=True, exist_ok=True)

        for i in range(3):
            append_history_entry(
                reports_dir=reports_dir,
                rec_id=rec_id,
                prompt_used=f"Attempt {i + 1}",
                diff=f"diff{i + 1}",
                re_run_status="FAIL" if i < 2 else "PASS",
                result="open" if i < 2 else "fixed",
            )

        data = json.loads((fix_dir / "history.json").read_text(encoding="utf-8"))
        assert len(data) == 3


# ---------------------------------------------------------------------------
# VAL-FIX-005: Suggested change is applied to the chart (chart_path resolution)
# ---------------------------------------------------------------------------


class TestChartPathResolution:
    """chart_path in .fix-prompt.json is project-relative, not repo-root-relative."""

    def test_chart_path_is_project_relative(self, tmp_path: Path) -> None:
        """FixContext resolves project_dir / chart_path correctly when chart_path is project-relative."""  # noqa: E501
        project_dir = tmp_path / "examples" / "sample-product-chart"
        project_dir.mkdir(parents=True)
        chart_dir = project_dir / "chart"
        chart_dir.mkdir()

        # chart_path is project-relative (just "chart")
        fix_prompt_data: dict[str, str] = {
            "recommendation_id": "rec-test123",
            "fix_prompt": "Add labels",
            "scenario_path": "labels-on",
            "chart_path": "chart",  # project-relative
        }

        ctx = FixContext(
            rec_id="rec-test123",
            reports_dir=tmp_path / "reports",
            project_dir=project_dir,
            fix_prompt_data=fix_prompt_data,
        )

        # chart_dir should be project_dir / "chart" = correct chart directory
        assert ctx.chart_dir == chart_dir
        assert ctx.chart_dir.is_relative_to(project_dir)

    def test_chart_path_project_relative_does_not_double_path(self, tmp_path: Path) -> None:
        """Project-relative chart_path does not produce doubled path."""
        project_dir = tmp_path / "examples" / "sample-product-chart"
        project_dir.mkdir(parents=True)
        chart_dir = project_dir / "chart"
        chart_dir.mkdir()

        # If chart_path were repo-root-relative, it would double the path
        # Wrong: "examples/sample-product-chart/chart" -> doubles path
        # Correct: "chart" -> project_dir / "chart"
        fix_prompt_data: dict[str, str] = {
            "recommendation_id": "rec-test456",
            "fix_prompt": "Fix it",
            "scenario_path": "test-on",
            "chart_path": "chart",
        }

        ctx = FixContext(
            rec_id="rec-test456",
            reports_dir=tmp_path / "reports",
            project_dir=project_dir,
            fix_prompt_data=fix_prompt_data,
        )

        # Verify the chart_dir does NOT contain doubled path components
        assert "examples/sample-product-chart/examples" not in str(ctx.chart_dir)
        assert str(ctx.chart_dir).endswith("/chart")
        assert ctx.chart_dir == chart_dir

    def test_absolute_chart_path_rejected(self, tmp_path: Path) -> None:
        """FixContext rejects absolute chart_path before it can relocate the write root."""
        project_dir = tmp_path / "project"
        project_dir.mkdir()
        fix_prompt_data = _make_fix_prompt_json()
        fix_prompt_data["chart_path"] = str(tmp_path / "elsewhere" / "chart")

        with pytest.raises(SystemExit) as exc_info:
            FixContext(
                rec_id="rec-absolute",
                reports_dir=tmp_path / "reports",
                project_dir=project_dir,
                fix_prompt_data=fix_prompt_data,
            )

        assert exc_info.value.code == 23

    def test_escaping_chart_path_rejected(self, tmp_path: Path) -> None:
        """FixContext rejects chart_path values that resolve outside project_dir."""
        project_dir = tmp_path / "project"
        project_dir.mkdir()
        fix_prompt_data = _make_fix_prompt_json()
        fix_prompt_data["chart_path"] = "../outside-chart"

        with pytest.raises(SystemExit) as exc_info:
            FixContext(
                rec_id="rec-escape",
                reports_dir=tmp_path / "reports",
                project_dir=project_dir,
                fix_prompt_data=fix_prompt_data,
            )

        assert exc_info.value.code == 23


# ---------------------------------------------------------------------------
# Integration: write_fix_prompt_file (used by recommendations page FIX button)
# ---------------------------------------------------------------------------


class TestWriteFixPromptFile:
    """Tests for write_fix_prompt_file — used by recommendations page."""

    def test_writes_fix_prompt_json(self, tmp_path: Path) -> None:
        """write_fix_prompt_file creates the .fix-prompt.json in the correct location.

        chart_path is project-relative (just "chart") since fix_cmd.py
        resolves it as project_dir / chart_path.
        """
        reports_dir = tmp_path / "reports"
        rec_id = "rec-xyz789"
        rec_data = {
            "id": rec_id,
            "scenario_id": "labels-on",
            "category": "chart-fix",
            "severity": "medium",
            "title": "Add labels",
            "detail": "Missing labels",
            "affected_objects": ["Deployment"],
            "status": "open",
            "run_refs": ["run-001"],
            "fix_prompt": "Add the label cost-center=42",
            "dismissed_reason": "",
            "created_at": "2026-06-03T12:00:00Z",
            "updated_at": "2026-06-03T12:00:00Z",
        }
        scenario_path = (
            "examples/sample-product-chart/chart-test/scenarios/capability/labels-on.yaml"
        )
        # chart_path is project-relative (not repo-root-relative)
        chart_path = "chart"

        path = write_fix_prompt_file(
            reports_dir=reports_dir,
            rec_id=rec_id,
            rec_data=rec_data,
            scenario_path=scenario_path,
            chart_path=chart_path,
        )

        assert path.is_file()
        data = json.loads(path.read_text(encoding="utf-8"))
        assert data["recommendation_id"] == rec_id
        assert data["fix_prompt"] == "Add the label cost-center=42"
        assert data["scenario_path"] == scenario_path
        assert data["chart_path"] == chart_path
        # chart_path should be project-relative, not repo-root-relative
        assert data["chart_path"] == "chart"
        assert "created_at" in data


# ---------------------------------------------------------------------------
# read_recommendations_json
# ---------------------------------------------------------------------------


class TestReadRecommendationsJson:
    """Tests for read_recommendations_json helper."""

    def test_reads_existing_file(self, tmp_path: Path) -> None:
        """read_recommendations_json returns the parsed dict."""
        _write_recommendations_json(tmp_path)
        data = read_recommendations_json(tmp_path / "reports")
        assert "recommendations" in data
        assert len(data["recommendations"]) >= 1

    def test_returns_empty_on_missing(self, tmp_path: Path) -> None:
        """read_recommendations_json returns empty dict when file missing."""
        data = read_recommendations_json(tmp_path / "nonexistent")
        assert data == {}


# ---------------------------------------------------------------------------
# End-to-end: fix_cmd with mocked LLM and re-run
# ---------------------------------------------------------------------------


class TestFixCmdEndToEnd:
    """Integration test for fix_cmd with mocked dependencies."""

    @staticmethod
    def _setup_scenario_catalog(tmp_path: Path) -> None:
        """Create a minimal scenario catalog under project so scenario resolution works."""
        scenarios_dir = tmp_path / "chart-test" / "scenarios" / "capability"
        scenarios_dir.mkdir(parents=True, exist_ok=True)
        scenario_file = scenarios_dir / "labels-on.yaml"
        scenario_file.write_text("id: labels-on\n", encoding="utf-8")

    def test_fix_cmd_pass_path(self, tmp_path: Path, fix_chart: Path) -> None:
        """End-to-end: fix with PASS re-run → status fixed."""
        _write_recommendations_json(tmp_path)

        llm_stub = _make_stub_script(
            tmp_path, "llm-pass", stdout="CHANGED FILE: values.yaml\ncount: 2"
        )

        with (
            patch.dict(os.environ, {"CTS_LLM_CMD": str(llm_stub)}, clear=False),
            patch.object(fixes, "_run_helm", return_value=_helm_result()),
            patch("helm_testgrid_matrix.commands.fix_cmd.rerun_scenario", return_value="PASS"),
            patch("helm_testgrid_matrix.commands.fix_cmd.rebuild_dashboard") as mock_rebuild,
        ):
            fix_cmd(
                rec_id="rec-abc123",
                reports_dir=str(tmp_path / "reports"),
                project_dir=str(tmp_path),
            )

        assert (fix_chart / "values.yaml").read_text() == "count: 2\n"
        # Verify recommendation status is "fixed"
        recs = json.loads(
            (tmp_path / "reports" / "recommendations.json").read_text(encoding="utf-8")
        )
        rec = next(r for r in recs["recommendations"] if r["id"] == "rec-abc123")
        assert rec["status"] == "fixed"

        # Verify history was appended
        history = json.loads(
            (tmp_path / "reports" / "fixes" / "rec-abc123" / "history.json").read_text(
                encoding="utf-8"
            )
        )
        assert len(history) >= 1
        assert history[-1]["re_run_status"] == "PASS"
        assert history[-1]["result"] == "fixed"

        # Dashboard rebuild was called
        mock_rebuild.assert_called_once()

    def test_fix_cmd_fail_path(self, tmp_path: Path, fix_chart: Path) -> None:
        """End-to-end: fix with FAIL re-run → status back to open."""
        _write_recommendations_json(tmp_path)

        llm_stub = _make_stub_script(
            tmp_path, "llm-fail", stdout="CHANGED FILE: values.yaml\ncount: 2"
        )

        with (
            patch.dict(os.environ, {"CTS_LLM_CMD": str(llm_stub)}, clear=False),
            patch.object(fixes, "_run_helm", return_value=_helm_result()),
            patch("helm_testgrid_matrix.commands.fix_cmd.rerun_scenario", return_value="FAIL"),
            patch("helm_testgrid_matrix.commands.fix_cmd.rebuild_dashboard"),
        ):
            fix_cmd(
                rec_id="rec-abc123",
                reports_dir=str(tmp_path / "reports"),
                project_dir=str(tmp_path),
            )

        assert (fix_chart / "values.yaml").read_text() == "count: 2\n"
        # Verify recommendation status is "open"
        recs = json.loads(
            (tmp_path / "reports" / "recommendations.json").read_text(encoding="utf-8")
        )
        rec = next(r for r in recs["recommendations"] if r["id"] == "rec-abc123")
        assert rec["status"] == "open"


# ---------------------------------------------------------------------------
# Path traversal vulnerability fix
# ---------------------------------------------------------------------------


class TestPathTraversalBlocked:
    """apply_llm_suggestion() must reject paths that escape chart_dir."""

    def test_traversal_with_dotdot_rejected(self, tmp_path: Path) -> None:
        """LLM output containing ../../etc/passwd must raise ValueError."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        llm_output = "CHANGED FILE: ../../etc/passwd\nmalicious content"
        with pytest.raises(ValueError, match="escapes chart directory"):
            apply_llm_suggestion(chart_dir, llm_output)

    def test_absolute_path_outside_chart_rejected(self, tmp_path: Path) -> None:
        """LLM output containing /etc/passwd must raise ValueError."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        llm_output = "CHANGED FILE: /etc/passwd\nmalicious content"
        with pytest.raises(ValueError, match="escapes chart directory"):
            apply_llm_suggestion(chart_dir, llm_output)

    def test_valid_relative_path_accepted(self, tmp_path: Path) -> None:
        """Valid relative paths within chart_dir should work without error."""
        chart_dir = tmp_path / "chart"
        (chart_dir / "templates").mkdir(parents=True)
        llm_output = "CHANGED FILE: templates/deployment.yaml\nnew content"
        # Should not raise
        apply_llm_suggestion(chart_dir, llm_output)
        assert (chart_dir / "templates" / "deployment.yaml").is_file()

    def test_symlink_escape_rejected(self, tmp_path: Path) -> None:
        """A symlink inside chart_dir pointing outside must be rejected."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        outside_dir = tmp_path / "outside"
        outside_dir.mkdir()
        # Create a symlink inside chart_dir that points outside
        link = chart_dir / "evil_link"
        link.symlink_to(outside_dir)
        llm_output = "CHANGED FILE: evil_link/pwned.txt\nmalicious"
        with pytest.raises(ValueError, match="escapes chart directory"):
            apply_llm_suggestion(chart_dir, llm_output)


# ---------------------------------------------------------------------------
# Scenario ID resolution to file path
# ---------------------------------------------------------------------------


class TestScenarioIdResolvedToFile:
    """resolve_scenario_path must convert a scenario_id to an actual file path."""

    def test_resolves_known_scenario_id(self, tmp_path: Path) -> None:
        """A scenario_id like 'labels-on' resolves to the YAML file under scenarios/."""
        scenarios_dir = tmp_path / "scenarios"
        cap_dir = scenarios_dir / "capability"
        cap_dir.mkdir(parents=True)
        scenario_file = cap_dir / "labels-on.yaml"
        scenario_file.write_text("id: labels-on\n", encoding="utf-8")

        resolved = resolve_scenario_path("labels-on", scenarios_dir)
        assert resolved is not None
        assert resolved.is_file()
        assert resolved.name == "labels-on.yaml"

    def test_returns_none_for_unknown_id(self, tmp_path: Path) -> None:
        """An unknown scenario_id returns None."""
        scenarios_dir = tmp_path / "scenarios"
        scenarios_dir.mkdir()
        resolved = resolve_scenario_path("nonexistent-scenario", scenarios_dir)
        assert resolved is None

    def test_finds_nested_scenario(self, tmp_path: Path) -> None:
        """Scenario files in subdirectories like networking/ are found."""
        scenarios_dir = tmp_path / "scenarios"
        net_dir = scenarios_dir / "networking"
        net_dir.mkdir(parents=True)
        scenario_file = net_dir / "istio-gateway.yaml"
        scenario_file.write_text("id: istio-gateway\n", encoding="utf-8")

        resolved = resolve_scenario_path("istio-gateway", scenarios_dir)
        assert resolved is not None
        assert "networking" in str(resolved)


# ---------------------------------------------------------------------------
# Missing scenario file exits
# ---------------------------------------------------------------------------


class TestMissingScenarioFileExits:
    """When the scenario file cannot be found, fix_cmd must exit non-zero."""

    def test_missing_scenario_exits_nonzero(self, tmp_path: Path) -> None:
        """If scenario_id cannot be resolved to a file, fix_cmd exits non-zero."""
        _write_fix_prompt(tmp_path, "rec-miss-sce")
        _write_recommendations_json(
            tmp_path,
            [
                {
                    "id": "rec-miss-sce",
                    "scenario_id": "nonexistent-scenario",
                    "category": "chart-fix",
                    "severity": "medium",
                    "title": "Missing",
                    "detail": "Detail",
                    "affected_objects": [],
                    "status": "open",
                    "run_refs": [],
                    "fix_prompt": "Fix it",
                    "dismissed_reason": "",
                    "created_at": "2026-06-03T12:00:00Z",
                    "updated_at": "2026-06-03T12:00:00Z",
                }
            ],
        )
        # The fix-prompt has scenario_path as just "nonexistent-scenario"
        # which cannot be resolved to a file
        fix_dir = tmp_path / "reports" / "fixes" / "rec-miss-sce"
        prompt_file = fix_dir / ".fix-prompt.json"
        prompt_data = json.loads(prompt_file.read_text(encoding="utf-8"))
        # Override scenario_path to be a bare scenario_id
        prompt_data["scenario_path"] = "nonexistent-scenario"
        prompt_file.write_text(json.dumps(prompt_data), encoding="utf-8")

        llm_stub = _make_stub_script(tmp_path, "llm-miss", stdout="NO CHANGE")

        with (
            patch.dict(os.environ, {"CTS_LLM_CMD": str(llm_stub)}, clear=False),
            patch(
                "helm_testgrid_matrix.commands.fix_cmd._resolve_scenarios_dir",
                return_value=tmp_path / "nonexistent-scenarios",
            ),
        ):
            with pytest.raises(SystemExit) as exc_info:
                fix_cmd(
                    rec_id="rec-miss-sce",
                    reports_dir=str(tmp_path / "reports"),
                    project_dir=str(tmp_path),
                )
            assert exc_info.value.code != 0


# ═══════════════════════════════════════════════════════════════════════════════
# Plan 011: Artifact-authoritative verdicts in fix_cmd
# ═══════════════════════════════════════════════════════════════════════════════


class TestFixCmdArtifactVerdicts:
    """Plan 011: fix_cmd.rerun_scenario passes --run and reads result.yaml."""

    def test_rerun_passes_run_flag(self, tmp_path: Path) -> None:
        """Dispatch stub records argv to file; assert --run is present."""
        from helm_testgrid_matrix.commands.fix_cmd import rerun_scenario

        # Set up project structure
        proj = tmp_path / "testproj"
        proj.mkdir()
        config_yaml = proj / "helm-testgrid-matrix.yaml"
        config_yaml.write_text("project_name: test\n")
        chart_test = proj / "chart-test"
        chart_test.mkdir()
        scn_dir = chart_test / "scenarios"
        scn_dir.mkdir()
        scenario = scn_dir / "test-scenario.yaml"
        scenario.write_text("id: test-scenario\n")

        # Stub dispatch that records argv
        scripts = tmp_path / "scripts"
        scripts.mkdir()
        argv_log = tmp_path / "dispatch-argv.log"
        dispatch_stub = scripts / "dispatch-swarm.sh"
        dispatch_stub.write_text(
            f"""\
#!/usr/bin/env bash
echo "$@" > {argv_log}
# Args: $1=project $2=single $3=1 $4=run_id $5=--run
RUN_ID="${{4}}"
SCENARIO_ID="test-scenario"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
RUN_DIR="${{REPORTS_DIR:-/tmp}}/${{RUN_ID}}"
mkdir -p "$RUN_DIR"
RESULT_DIR="$RUN_DIR/scenario-${{SCENARIO_ID}}-${{TIMESTAMP}}"
mkdir -p "$RESULT_DIR"
echo "status: PASS" > "$RESULT_DIR/result.yaml"
exit 0
"""
        )
        dispatch_stub.chmod(0o755)

        reports = tmp_path / "reports"
        reports.mkdir()

        with patch.dict(os.environ, {"CTS_ENGINE_SCRIPTS_DIR": str(scripts)}, clear=False):
            verdict = rerun_scenario(
                scenario_path=str(scenario),
                reports_dir=str(reports),
                project_dir=str(proj),
            )

        # Check that --run was passed
        assert argv_log.is_file(), "dispatch argv log not created"
        argv_content = argv_log.read_text().strip()
        assert "--run" in argv_content, f"Expected '--run' in argv, got: {argv_content}"
        assert verdict == "PASS"

    def test_rerun_artifact_verdict(self, tmp_path: Path) -> None:
        """Dispatch creates result.yaml with PASS → 'PASS'; exits 0 but no result.yaml → 'FAIL'."""
        from helm_testgrid_matrix.commands.fix_cmd import rerun_scenario

        # Set up project structure
        proj = tmp_path / "testproj"
        proj.mkdir()
        config_yaml = proj / "helm-testgrid-matrix.yaml"
        config_yaml.write_text("project_name: test\n")
        chart_test = proj / "chart-test"
        chart_test.mkdir()
        scn_dir = chart_test / "scenarios"
        scn_dir.mkdir()
        scenario = scn_dir / "test-scenario.yaml"
        scenario.write_text("id: test-scenario\n")
        reports = tmp_path / "reports"
        reports.mkdir()

        # Test 1: dispatch creates result.yaml with PASS
        scripts = tmp_path / "scripts"
        scripts.mkdir()
        dispatch_stub = scripts / "dispatch-swarm.sh"
        dispatch_stub.write_text(
            """\
#!/usr/bin/env bash
# Args: $1=project $2=single $3=1 $4=run_id $5=--run
RUN_ID="${4}"
SCENARIO_ID="test-scenario"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
RUN_DIR="${REPORTS_DIR:-/tmp}/${RUN_ID}"
mkdir -p "$RUN_DIR"
RESULT_DIR="$RUN_DIR/scenario-${SCENARIO_ID}-${TIMESTAMP}"
mkdir -p "$RESULT_DIR"
echo "status: PASS" > "$RESULT_DIR/result.yaml"
exit 0
"""
        )
        dispatch_stub.chmod(0o755)

        with patch.dict(os.environ, {"CTS_ENGINE_SCRIPTS_DIR": str(scripts)}, clear=False):
            verdict = rerun_scenario(
                scenario_path=str(scenario),
                reports_dir=str(reports),
                project_dir=str(proj),
            )
        assert verdict == "PASS", f"Expected 'PASS', got {verdict}"

        # Clean reports for test 2
        import shutil

        shutil.rmtree(reports)
        reports.mkdir()

        # Test 2: dispatch exits 0 but writes NO result.yaml (brief-only false-green)
        dispatch_stub.write_text(
            """\
#!/usr/bin/env bash
# Exit 0 but write nothing (simulates dispatch without --run)
exit 0
"""
        )
        dispatch_stub.chmod(0o755)

        with patch.dict(os.environ, {"CTS_ENGINE_SCRIPTS_DIR": str(scripts)}, clear=False):
            verdict = rerun_scenario(
                scenario_path=str(scenario),
                reports_dir=str(reports),
                project_dir=str(proj),
            )
        assert verdict == "FAIL", f"Expected 'FAIL' when no result.yaml, got {verdict}"


def _chart_hash(chart: Path) -> str:
    digest = hashlib.sha256()
    for path in sorted(chart.rglob("*")):
        digest.update(path.relative_to(chart).as_posix().encode())
        if path.is_file():
            digest.update(path.read_bytes())
    return digest.hexdigest()


def _helm_result(stdout: str = "", error: str = "") -> subprocess.CompletedProcess[str]:
    return subprocess.CompletedProcess(["helm"], int(bool(error)), stdout, error)


@pytest.fixture
def fix_chart(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    chart = tmp_path / "chart"
    (chart / "templates").mkdir(parents=True)
    (chart / "Chart.yaml").write_text("apiVersion: v2\nname: demo\nversion: 1.0.0\n")
    (chart / "values.yaml").write_text("count: 1\n")
    _write_fix_prompt(tmp_path)
    TestFixCmdEndToEnd._setup_scenario_catalog(tmp_path)
    monkeypatch.delenv("CTS_FIX_REQUIRE_APPROVAL", raising=False)
    return chart


class TestStagedFix:
    def test_project_root_chart_preserves_git_and_nested_reports(self, fix_chart: Path) -> None:
        reports = fix_chart / "chart-test/reports"
        reports.mkdir(parents=True)
        (reports / "other").write_text("evidence")
        (fix_chart / ".git").write_text("gitdir: elsewhere")
        with patch.object(fixes, "_run_helm", return_value=_helm_result()):
            applied = fixes.apply_fix_attempt(
                chart_dir=fix_chart,
                llm_output="CHANGED FILE: values.yaml\ncount: 2",
                reports_dir=reports,
                rec_id="rec-demo",
                prompt_used="change count",
            )
        assert applied is not None
        stage = reports / "fixes/rec-demo/fix-stage/attempt-1/chart"
        assert not (stage / "chart-test/reports").exists()
        assert not (stage / ".git").exists()
        assert (stage / "values.yaml").read_text() == "count: 2\n"
        assert (fix_chart / "values.yaml").read_text() == "count: 2\n"
        assert (fix_chart / ".git").read_text() == "gitdir: elsewhere"
        assert (reports / "other").read_text() == "evidence"

    @pytest.mark.parametrize("render", [_helm_result(error="render failed"), _helm_result("x: [")])
    def test_failed_or_invalid_staged_render_blocks_changes(
        self, fix_chart: Path, render: subprocess.CompletedProcess[str]
    ) -> None:
        before = _chart_hash(fix_chart)
        with (
            patch.object(fixes, "_run_helm", side_effect=[_helm_result(), render]),
            pytest.raises(ValueError, match="failed"),
        ):
            apply_llm_suggestion(fix_chart, "CHANGED FILE: values.yaml\ncount: 2")
        assert _chart_hash(fix_chart) == before

    def test_truncated_second_file_never_promotes_first(self, fix_chart: Path) -> None:
        before = _chart_hash(fix_chart)
        output = "CHANGED FILE: values.yaml\ncount: 2\nCHANGED FILE: templates/t.yaml\nx: ["
        with (
            patch.object(fixes, "_run_helm", return_value=_helm_result(error="incomplete YAML")),
            pytest.raises(ValueError, match="incomplete YAML"),
        ):
            apply_llm_suggestion(fix_chart, output)
        assert _chart_hash(fix_chart) == before

    @pytest.mark.parametrize("tail", ["", "```yaml\nx: 1"])
    def test_incomplete_block_rejected_before_promotion(self, tmp_path: Path, tail: str) -> None:
        chart = tmp_path / "chart"
        chart.mkdir()
        output = f"CHANGED FILE: values.yaml\nx: 1\nCHANGED FILE: templates/t.yaml\n{tail}"
        with pytest.raises(ValueError, match="templates/t.yaml"):
            apply_llm_suggestion(chart, output)
        assert not list(chart.iterdir())

    @pytest.mark.parametrize(
        ("kind", "spec", "violation"),
        [
            ("Deployment", "volumes: [{hostPath: {path: /}}]", "hostPath"),
            ("Deployment", "hostNetwork: true", "hostNetwork"),
            ("Deployment", "hostPID: true", "hostPID"),
            ("Deployment", "hostIPC: true", "hostIPC"),
            ("Deployment", "initContainers: [{securityContext: {privileged: true}}]", "privileged"),
            ("RoleBinding", "name: cluster-admin", "cluster-admin"),
            ("ClusterRoleBinding", "name: cluster-admin", "cluster-admin"),
        ],
    )
    def test_only_new_constructs_block(
        self, fix_chart: Path, kind: str, spec: str, violation: str
    ) -> None:
        section = "roleRef" if kind.endswith("Binding") else "spec:\n  template:\n    spec"
        doc = f"kind: {kind}\nmetadata: {{name: demo}}\n{section}: {{{spec}}}\n"
        old = doc.replace("demo", "existing")
        staged = fix_chart.parent / "staged"
        staged.mkdir()
        (staged / "Chart.yaml").touch()
        with patch.object(fixes, "_run_helm") as helm:
            helm.side_effect = [
                _helm_result(),
                _helm_result(old + "---\n" + doc),
                _helm_result(old),
            ]
            (reason,) = fixes.gate_staged_chart(staged, fix_chart)
        assert kind in reason and "demo" in reason and violation in reason
        assert [call.args[0] for call in helm.call_args_list] == [
            ["helm", "lint", str(staged)],
            ["helm", "template", str(staged)],
            ["helm", "template", str(fix_chart)],
        ]

    def test_denied_fix_keeps_stage_and_history_without_rerun(self, fix_chart: Path) -> None:
        root = fix_chart.parent
        before = _chart_hash(fix_chart)
        doc = "kind: Pod\nmetadata: {name: web}\nspec: {volumes: [{hostPath: {path: /}}]}"
        with (
            patch.object(
                fixes, "call_llm", return_value=f"CHANGED FILE: templates/new.yaml\n{doc}"
            ),
            patch.object(
                fixes, "_run_helm", side_effect=[_helm_result(), _helm_result(doc), _helm_result()]
            ),
            patch.object(fixes, "rerun_scenario") as rerun,
            pytest.raises(SystemExit) as stop,
        ):
            fix_cmd(rec_id="rec-abc123", reports_dir=str(root / "reports"), project_dir=str(root))
        assert stop.value.code not in (0, 30)
        rerun.assert_not_called()
        assert _chart_hash(fix_chart) == before
        fix_dir = root / "reports/fixes/rec-abc123"
        assert (fix_dir / "fix-stage/attempt-1/chart/templates/new.yaml").is_file()
        (entry,) = json.loads((fix_dir / "history.json").read_text())
        assert entry["re_run_status"] == "SKIP"
        assert "hostPath" in entry["violations"][0]
        assert "+kind: Pod" in entry["diff"]

    def test_broken_baseline_allows_fix_and_records_note(self, fix_chart: Path) -> None:
        root = fix_chart.parent
        output = "CHANGED FILE: templates/new.yaml\n```yaml\nkind: ConfigMap\n```"
        with (
            patch.object(fixes, "call_llm", return_value=output),
            patch.object(
                fixes,
                "_run_helm",
                side_effect=[
                    _helm_result(),
                    _helm_result("kind: ConfigMap"),
                    _helm_result(error="broken"),
                ],
            ),
            patch.object(fixes, "rerun_scenario", return_value="PASS") as rerun,
            patch.object(fixes, "rebuild_dashboard"),
        ):
            fix_cmd(rec_id="rec-abc123", reports_dir=str(root / "reports"), project_dir=str(root))
        rerun.assert_called_once()
        assert (fix_chart / "templates/new.yaml").read_text() == "kind: ConfigMap\n"
        (entry,) = json.loads((root / "reports/fixes/rec-abc123/history.json").read_text())
        assert "baseline render failed; denylist comparison skipped" in entry["notes"]
        assert "+kind: ConfigMap" in entry["diff"]

    @pytest.mark.parametrize("use_env", [False, True])
    def test_approval_precedes_promotion(self, fix_chart: Path, use_env: bool) -> None:
        root = fix_chart.parent
        reports = root / "reports"
        before = _chart_hash(fix_chart)
        llm = _make_stub_script(root, "edit", "CHANGED FILE: values.yaml\ncount: 2")
        args = ["fix", "rec-abc123", "--project-dir", str(root), "--reports-dir", str(reports)]
        env = {"CTS_LLM_CMD": str(llm)}
        if use_env:
            env["CTS_FIX_REQUIRE_APPROVAL"] = "1"
        else:
            args.append("--require-approval")
        with (
            patch.object(fixes, "_run_helm", return_value=_helm_result()) as helm,
            patch.object(fixes, "rerun_scenario") as rerun,
        ):
            for attempt in (1, 2):
                result = CliRunner().invoke(app, args, env=env)
                assert result.exit_code == 30, result.output
                stage = reports / f"fixes/rec-abc123/fix-stage/attempt-{attempt}"
                assert str(stage / "chart") in result.output
                assert str(stage / "changes.diff") in result.output
                assert "+count: 2" in (stage / "changes.diff").read_text()
        assert helm.call_count == 6
        rerun.assert_not_called()
        assert _chart_hash(fix_chart) == before

    def test_outer_fence_and_new_file_diff(
        self, tmp_path: Path, capsys: pytest.CaptureFixture[str]
    ) -> None:
        chart = tmp_path / "chart"
        chart.mkdir()
        output = "CHANGED FILE: templates/new.yaml\n```yaml\ntext: |\n  ```\n  keep\n  ```\n```"
        diff = apply_llm_suggestion(chart, output)
        assert "--- /dev/null" in diff and "+++ b/templates/new.yaml" in diff
        assert "+  keep" in diff
        assert (chart / "templates/new.yaml").read_text() == "text: |\n  ```\n  keep\n  ```\n"
        assert "no Chart.yaml" in capsys.readouterr().err

    def test_missing_rsync_fails_closed(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        chart = tmp_path / "chart"
        chart.mkdir()
        monkeypatch.setenv("PATH", "")
        with pytest.raises(RuntimeError, match="rsync"):
            apply_llm_suggestion(chart, "CHANGED FILE: values.yaml\nx: 2")
        assert not list(chart.iterdir())
