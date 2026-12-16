"""Tests for ``helm-testgrid-matrix check`` command.

Covers:
  - Validation errors → exit 2, no subprocess call
  - Compiled scenario passes schema
  - Test order preserved
  - run-scenario.sh receives expected argv/env
  - Verdict mapping: PASS→0, FAIL→1, missing→1
  - Path traversal prevention
"""

from __future__ import annotations

import shutil
from collections.abc import Callable
from pathlib import Path
from typing import Any
from unittest.mock import MagicMock

import pytest
import yaml

from helm_testgrid_matrix.commands.check_cmd import (
    _build_scenario,
    _print_results_table,
    _slugify_release,
    _validate_chart,
    _validate_release_name,
    _validate_success_yaml,
    _validate_values_files,
    check_cmd,
)
from helm_testgrid_matrix.commands.generate_author_cmd import _validate_against_schema

# ═══════════════════════════════════════════════════════════════════════════════
# Validation tests
# ═══════════════════════════════════════════════════════════════════════════════


class TestSuccessYamlValidation:
    """Validate success.yaml structure and test definitions."""

    def test_missing_file_exits_2(self, tmp_path: Path) -> None:
        """Missing success.yaml → exit 2."""
        missing = tmp_path / "missing.yaml"
        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(missing)
        assert exc_info.value.code == 2

    def test_invalid_yaml_exits_2(self, tmp_path: Path) -> None:
        """Unparseable YAML → exit 2."""
        invalid = tmp_path / "invalid.yaml"
        invalid.write_text("{ invalid yaml: [")
        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(invalid)
        assert exc_info.value.code == 2

    def test_wrong_root_structure_exits_2(self, tmp_path: Path) -> None:
        """Root not exactly {success: ...} → exit 2."""
        wrong = tmp_path / "wrong.yaml"
        wrong.write_text("wrong_key:\n  tests: {}\n")
        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(wrong)
        assert exc_info.value.code == 2

    def test_unknown_key_exits_2(self, tmp_path: Path) -> None:
        """Unknown key in success → exit 2."""
        unknown = tmp_path / "unknown.yaml"
        unknown.write_text("success:\n  tests: {}\n  extra: value\n")
        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(unknown)
        assert exc_info.value.code == 2

    def test_empty_tests_exits_2(self, tmp_path: Path) -> None:
        """Empty tests mapping → exit 2."""
        empty = tmp_path / "empty.yaml"
        empty.write_text("success:\n  tests: {}\n")
        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(empty)
        assert exc_info.value.code == 2

    def test_invalid_test_name_exits_2(self, tmp_path: Path) -> None:
        """Test name violates regex → exit 2."""
        invalid = tmp_path / "invalid.yaml"
        script = tmp_path / "script.sh"
        script.write_text("#!/bin/sh\nexit 0\n")
        script.chmod(0o755)
        invalid.write_text(f"success:\n  tests:\n    Invalid-Name: {script}\n")
        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(invalid)
        assert exc_info.value.code == 2

    def test_missing_script_exits_2(self, tmp_path: Path) -> None:
        """Script path not found → exit 2."""
        missing = tmp_path / "missing.yaml"
        missing.write_text("success:\n  tests:\n    check: ./missing.sh\n")
        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(missing)
        assert exc_info.value.code == 2

    def test_non_executable_script_exits_2(self, tmp_path: Path) -> None:
        """Script not executable → exit 2."""
        non_exec = tmp_path / "non_exec.yaml"
        script = tmp_path / "script.sh"
        script.write_text("#!/bin/sh\nexit 0\n")
        # Don't make it executable
        non_exec.write_text(f"success:\n  tests:\n    check: {script}\n")
        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(non_exec)
        assert exc_info.value.code == 2

    def test_valid_success_yaml(self, tmp_path: Path) -> None:
        """Valid success.yaml returns test scripts mapping."""
        script1 = tmp_path / "script1.sh"
        script1.write_text("#!/bin/sh\nexit 0\n")
        script1.chmod(0o755)

        script2 = tmp_path / "script2.sh"
        script2.write_text("#!/bin/sh\nexit 0\n")
        script2.chmod(0o755)

        success = tmp_path / "success.yaml"
        success.write_text(
            "success:\n  tests:\n    check_api: ./script1.sh\n    check_db: ./script2.sh\n"
        )

        result = _validate_success_yaml(success)
        assert len(result) == 2
        assert "check_api" in result
        assert "check_db" in result
        assert result["check_api"] == str(script1.resolve())
        assert result["check_db"] == str(script2.resolve())


class TestChartValidation:
    """Validate chart path and name extraction."""

    def test_missing_local_chart_exits_2(self) -> None:
        """Missing local chart directory → exit 2."""
        with pytest.raises(SystemExit) as exc_info:
            _validate_chart("/nonexistent/chart")
        assert exc_info.value.code == 2

    def test_chart_not_directory_exits_2(self, tmp_path: Path) -> None:
        """Chart path is a file, not directory → exit 2."""
        chart_file = tmp_path / "chart"
        chart_file.write_text("not a directory")
        with pytest.raises(SystemExit) as exc_info:
            _validate_chart(str(chart_file))
        assert exc_info.value.code == 2

    def test_missing_chart_yaml_exits_2(self, tmp_path: Path) -> None:
        """Chart directory without Chart.yaml → exit 2."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        with pytest.raises(SystemExit) as exc_info:
            _validate_chart(str(chart_dir))
        assert exc_info.value.code == 2

    def test_invalid_chart_yaml_exits_2(self, tmp_path: Path) -> None:
        """Chart.yaml not parseable → exit 2."""
        chart_dir = tmp_path / "chart"
        chart_dir.mkdir()
        (chart_dir / "Chart.yaml").write_text("{ invalid")
        with pytest.raises(SystemExit) as exc_info:
            _validate_chart(str(chart_dir))
        assert exc_info.value.code == 2

    def test_valid_local_chart(self, tmp_path: Path) -> None:
        """Valid local chart returns path and name."""
        chart_dir = tmp_path / "mychart"
        chart_dir.mkdir()
        (chart_dir / "Chart.yaml").write_text("name: my-app\nversion: 1.0.0\n")

        path, name = _validate_chart(str(chart_dir))
        assert path == str(chart_dir.resolve())
        assert name == "my-app"

    def test_oci_chart_returns_as_is(self) -> None:
        """OCI chart ref returns as-is with name extracted."""
        path, name = _validate_chart("oci://example.com/charts/nginx:1.0.0")
        assert path == "oci://example.com/charts/nginx:1.0.0"
        assert name == "nginx"

    def test_oci_chart_without_tag(self) -> None:
        """OCI chart ref without tag."""
        path, name = _validate_chart("oci://example.com/charts/app")
        assert path == "oci://example.com/charts/app"
        assert name == "app"


class TestReleaseNameValidation:
    """Validate release name as DNS-1123 label."""

    def test_valid_release_names(self) -> None:
        """Valid DNS-1123 labels pass."""
        _validate_release_name("myapp")
        _validate_release_name("my-app")
        _validate_release_name("app-123")
        _validate_release_name("123")

    def test_too_long_exits_2(self) -> None:
        """Release name > 53 chars → exit 2."""
        long_name = "a" * 54
        with pytest.raises(SystemExit) as exc_info:
            _validate_release_name(long_name)
        assert exc_info.value.code == 2

    def test_invalid_chars_exits_2(self) -> None:
        """Invalid characters → exit 2."""
        with pytest.raises(SystemExit) as exc_info:
            _validate_release_name("My_App")
        assert exc_info.value.code == 2

    def test_starts_with_dash_exits_2(self) -> None:
        """Starts with dash → exit 2."""
        with pytest.raises(SystemExit) as exc_info:
            _validate_release_name("-myapp")
        assert exc_info.value.code == 2

    def test_ends_with_dash_exits_2(self) -> None:
        """Ends with dash → exit 2."""
        with pytest.raises(SystemExit) as exc_info:
            _validate_release_name("myapp-")
        assert exc_info.value.code == 2


class TestValuesFilesValidation:
    """Validate values files exist."""

    def test_missing_values_file_exits_2(self) -> None:
        """Missing values file → exit 2."""
        with pytest.raises(SystemExit) as exc_info:
            _validate_values_files(["/nonexistent/values.yaml"])
        assert exc_info.value.code == 2

    def test_values_file_not_file_exits_2(self, tmp_path: Path) -> None:
        """Values path is a directory → exit 2."""
        values_dir = tmp_path / "values"
        values_dir.mkdir()
        with pytest.raises(SystemExit) as exc_info:
            _validate_values_files([str(values_dir)])
        assert exc_info.value.code == 2

    def test_valid_values_files(self, tmp_path: Path) -> None:
        """Valid values files return absolute paths."""
        values1 = tmp_path / "values1.yaml"
        values1.write_text("key: value1\n")
        values2 = tmp_path / "values2.yaml"
        values2.write_text("key: value2\n")

        result = _validate_values_files([str(values1), str(values2)])
        assert len(result) == 2
        assert result[0] == str(values1.resolve())
        assert result[1] == str(values2.resolve())


class TestSlugifyRelease:
    """Test release name slugification."""

    def test_lowercase(self) -> None:
        """Uppercase → lowercase."""
        assert _slugify_release("MyApp") == "myapp"

    def test_non_alphanumeric_replaced(self) -> None:
        """Non-alphanumeric → dash."""
        assert _slugify_release("my_app") == "my-app"
        assert _slugify_release("my.app") == "my-app"

    def test_trimmed(self) -> None:
        """Leading/trailing dashes trimmed."""
        assert _slugify_release("_myapp_") == "myapp"
        assert _slugify_release("-myapp-") == "myapp"

    def test_length_capped(self) -> None:
        """Long names capped to fit cluster name ≤ 45 chars."""
        # helm-testgrid-matrix-byo- = 28 chars, max slug = 17
        long_name = "a" * 30
        slug = _slugify_release(long_name)
        cluster_name = f"helm-testgrid-matrix-byo-{slug}"
        assert len(cluster_name) <= 45


# ═══════════════════════════════════════════════════════════════════════════════
# Scenario building tests
# ═══════════════════════════════════════════════════════════════════════════════


class TestBuildScenario:
    """Test scenario dict compilation."""

    def test_basic_scenario(self) -> None:
        """Basic scenario structure."""
        test_scripts = {"check_api": "/path/to/check.sh"}
        scenario = _build_scenario(
            chart="./chart",
            release="myapp",
            namespace="myapp",
            values_files=[],
            test_scripts=test_scripts,
            k8s_version=None,
        )

        assert scenario["id"] == "byo-myapp"
        assert scenario["cluster"]["provider"] == "kind"
        assert "k8s_version" not in scenario["cluster"]
        assert scenario["product"]["chart"] == "./chart"
        assert scenario["product"]["release"] == "myapp"
        assert scenario["product"]["namespace"] == "myapp"
        assert "values" not in scenario["product"]
        assert scenario["tags"] == ["byo"]

        # Asserts: helm-status-deployed, pods-ready, then smoke-script
        asserts = scenario["asserts"]
        assert len(asserts) == 3
        assert asserts[0]["type"] == "helm-status-deployed"
        assert asserts[1]["type"] == "pods-ready"
        assert asserts[2]["type"] == "smoke-script"
        assert asserts[2]["name"] == "check_api"
        assert asserts[2]["path"] == "/path/to/check.sh"

    def test_with_k8s_version(self) -> None:
        """K8s version included when specified."""
        scenario = _build_scenario(
            chart="./chart",
            release="myapp",
            namespace="myapp",
            values_files=[],
            test_scripts={"check": "/check.sh"},
            k8s_version="v1.31.0",
        )
        assert scenario["cluster"]["k8s_version"] == "v1.31.0"

    def test_with_values_files(self) -> None:
        """Values files included as list."""
        scenario = _build_scenario(
            chart="./chart",
            release="myapp",
            namespace="myapp",
            values_files=["/path/values1.yaml", "/path/values2.yaml"],
            test_scripts={"check": "/check.sh"},
            k8s_version=None,
        )
        assert scenario["product"]["values"] == ["/path/values1.yaml", "/path/values2.yaml"]

    def test_multiple_tests_preserve_order(self) -> None:
        """Multiple tests preserve insertion order."""
        # Python dicts preserve insertion order since 3.7
        test_scripts = {
            "check_api": "/api.sh",
            "check_db": "/db.sh",
            "check_cache": "/cache.sh",
        }
        scenario = _build_scenario(
            chart="./chart",
            release="myapp",
            namespace="myapp",
            values_files=[],
            test_scripts=test_scripts,
            k8s_version=None,
        )

        # First 2 are built-in asserts, then tests in order
        asserts = scenario["asserts"]
        assert len(asserts) == 5
        assert asserts[2]["name"] == "check_api"
        assert asserts[3]["name"] == "check_db"
        assert asserts[4]["name"] == "check_cache"


# ═══════════════════════════════════════════════════════════════════════════════
# Path traversal prevention
# ═══════════════════════════════════════════════════════════════════════════════


class TestPathTraversalPrevention:
    """Ensure path traversal in test names never reaches filesystem."""

    def test_slash_in_name_rejected(self, tmp_path: Path) -> None:
        """Test name with / rejected by regex."""
        script = tmp_path / "script.sh"
        script.write_text("#!/bin/sh\nexit 0\n")
        script.chmod(0o755)

        success = tmp_path / "success.yaml"
        success.write_text(f"success:\n  tests:\n    check/traversal: {script}\n")

        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(success)
        assert exc_info.value.code == 2

    def test_dotdot_in_name_rejected(self, tmp_path: Path) -> None:
        """Test name with .. rejected by regex."""
        script = tmp_path / "script.sh"
        script.write_text("#!/bin/sh\nexit 0\n")
        script.chmod(0o755)

        success = tmp_path / "success.yaml"
        success.write_text(f"success:\n  tests:\n    check..traversal: {script}\n")

        with pytest.raises(SystemExit) as exc_info:
            _validate_success_yaml(success)
        assert exc_info.value.code == 2


# ═══════════════════════════════════════════════════════════════════════════════
# Integration tests
# ═══════════════════════════════════════════════════════════════════════════════


def _byo_inputs(tmp_path: Path, *tests: str) -> tuple[Path, Path, Path]:
    """Chart dir, success.yaml (one executable script per test name), values file."""
    chart_dir = tmp_path / "chart"
    chart_dir.mkdir()
    (chart_dir / "Chart.yaml").write_text("name: myapp\nversion: 1.0.0\n")
    lines = ["success:", "  tests:"]
    for name in tests:
        script = tmp_path / f"{name}.sh"
        script.write_text("#!/bin/sh\nexit 0\n")
        script.chmod(0o755)
        lines.append(f"    {name}: ./{name}.sh")
    success = tmp_path / "success.yaml"
    success.write_text("\n".join(lines) + "\n")
    values = tmp_path / "values-ci.yaml"
    values.write_text("replicaCount: 2\n")
    return chart_dir, success, values


def _fake_runner(
    result_status: str | None, calls: list[tuple[list[str], dict[str, str]]]
) -> Callable[..., MagicMock]:
    """subprocess.run stand-in: run-scenario.sh writes result.yaml like the real runner
    (scenario-<id>-<ts>/result.yaml under REPORTS_DIR) and exits 0 regardless."""

    def run(cmd: list[str], **kwargs: Any) -> MagicMock:
        if any(str(c).endswith("run-scenario.sh") for c in cmd):
            env = kwargs["env"]
            calls.append((cmd, env))
            scenario = yaml.safe_load(Path(cmd[-1]).read_text())
            if result_status is not None:
                d = Path(env["REPORTS_DIR"]) / f"scenario-{scenario['id']}-20260101-000000"
                d.mkdir(parents=True)
                (d / "result.yaml").write_text(
                    f"scenario_id: {scenario['id']}\nasserts:\n"
                    f"  - type: smoke-script\n    name: check_api\n    status: {result_status}\n"
                    f"status: {result_status}\nlog_dir: {d}/artifacts/logs\n"
                )
            return MagicMock(returncode=0, stdout="", stderr="")
        return MagicMock(returncode=0, stdout="", stderr="")  # check-jsonschema

    return run


class TestCheckCmdIntegration:
    """check_cmd end to end with run-scenario.sh replaced by a fake that writes result.yaml."""

    def _check(self, tmp_path: Path, chart: Path, success: Path, values: list[str]) -> int:
        with pytest.raises(SystemExit) as exc_info:
            check_cmd(
                chart=str(chart),
                success=str(success),
                values=values,
                reports_dir=str(tmp_path / "reports"),
            )
        return int(exc_info.value.code or 0)

    def test_pass_runs_compiled_scenario_with_expected_env(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        chart, success, values = _byo_inputs(tmp_path, "check_api", "status_endpoint")
        calls: list[tuple[list[str], dict[str, str]]] = []
        monkeypatch.setattr("subprocess.run", _fake_runner("PASS", calls))

        assert self._check(tmp_path, chart, success, [str(values)]) == 0

        assert len(calls) == 1
        cmd, env = calls[0]
        assert cmd[0] == "bash"
        assert env["PROJECT_DIR"] == str(tmp_path)
        assert env["CLUSTER_NAME"] == "helm-testgrid-matrix-byo-myapp"
        assert env["KEEP_CLUSTER"] == "0"
        run_dir = Path(env["REPORTS_DIR"])
        assert run_dir.parent == tmp_path / "reports"
        scenario = yaml.safe_load(Path(cmd[-1]).read_text())
        assert scenario["product"]["values"] == [str(values.resolve())]
        assert [(a["type"], a.get("name")) for a in scenario["asserts"]] == [
            ("helm-status-deployed", None),
            ("pods-ready", None),
            ("smoke-script", "check_api"),
            ("smoke-script", "status_endpoint"),
        ]
        assert scenario["asserts"][2]["path"] == str((tmp_path / "check_api.sh").resolve())

    @pytest.mark.parametrize(
        ("reports_inside", "status"), [(True, "PASS"), (True, "FAIL"), (False, "PASS")]
    )
    def test_note_when_reports_land_inside_the_chart(
        self,
        tmp_path: Path,
        monkeypatch: pytest.MonkeyPatch,
        capsys: pytest.CaptureFixture[str],
        reports_inside: bool,
        status: str,
    ) -> None:
        chart, success, _ = _byo_inputs(tmp_path, "check_api")
        reports = chart / "reports" if reports_inside else tmp_path / "reports"
        monkeypatch.setattr("subprocess.run", _fake_runner(status, []))
        with pytest.raises(SystemExit):
            check_cmd(chart=str(chart), success=str(success), reports_dir=str(reports))
        err = capsys.readouterr().err
        assert ("NOTE: the reports are inside the chart directory" in err) is reports_inside

    @pytest.mark.parametrize("status", ["FAIL", "SKIP", "INTERRUPTED", None])
    def test_anything_but_pass_exits_1_even_when_runner_exits_0(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, status: str | None
    ) -> None:
        chart, success, _ = _byo_inputs(tmp_path, "check_api")
        monkeypatch.setattr("subprocess.run", _fake_runner(status, []))
        assert self._check(tmp_path, chart, success, []) == 1

    def test_invalid_input_exits_2_before_running(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        chart, success, _ = _byo_inputs(tmp_path, "check_api")
        calls: list[tuple[list[str], dict[str, str]]] = []
        monkeypatch.setattr("subprocess.run", _fake_runner("PASS", calls))
        assert self._check(tmp_path, chart, success, [str(tmp_path / "missing.yaml")]) == 2
        assert calls == []
        assert not (tmp_path / "reports").exists()


class TestPrintResultsTableWithoutAsserts:
    def test_stopped_before_asserts_names_stage(
        self, tmp_path: Path, capsys: pytest.CaptureFixture[str]
    ) -> None:
        result = tmp_path / "result.yaml"
        result.write_text(
            "status: FAIL\nfail_stage: cluster-up\nfail_msg: |\n  kind create failed\n"
        )
        assert _print_results_table(tmp_path, "myapp") is False
        err = capsys.readouterr().err
        assert "cluster-up" in err
        assert "kind create failed" in err
        assert f"Full results: {result}" in err
        assert "No asserts list" not in err

    def test_no_asserts_and_no_stage_keeps_old_message(
        self, tmp_path: Path, capsys: pytest.CaptureFixture[str]
    ) -> None:
        (tmp_path / "result.yaml").write_text("status: FAIL\n")
        assert _print_results_table(tmp_path, "myapp") is False
        assert "No asserts list" in capsys.readouterr().err


def test_compiled_scenario_passes_real_schema(tmp_path: Path) -> None:
    """The scenario check builds must satisfy engine/templates/scenario.schema.json."""
    assert shutil.which("check-jsonschema"), "validator missing: the schema check would be skipped"
    scenario = _build_scenario(
        chart=str(tmp_path / "chart"),
        release="myapp",
        namespace="myapp",
        values_files=[str(tmp_path / "a.yaml"), str(tmp_path / "b.yaml")],
        test_scripts={"check_api": str(tmp_path / "check.sh")},
        k8s_version="v1.33.1",
    )
    ok, err = _validate_against_schema(yaml.safe_dump(scenario))
    assert ok, err
