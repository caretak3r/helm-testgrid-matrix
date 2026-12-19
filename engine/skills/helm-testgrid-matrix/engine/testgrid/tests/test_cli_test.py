"""Tests for F-HST-1 — ``helm-testgrid-matrix test`` subcommand.

Validates VAL-TEST-001 through VAL-TEST-015 using stub scripts
(``CTS_ENGINE_SCRIPTS_DIR`` + ``CTS_LLM_CMD``).

VAL-TEST-016 is the single real end-to-end smoke run (NOT covered here).
"""

from __future__ import annotations

import json
import os
import re
from pathlib import Path
from textwrap import dedent

import pytest
import yaml
from typer.testing import CliRunner

from helm_testgrid_matrix.commands import dashboard_cmd, fix_cmd, test_cmd
from helm_testgrid_matrix.main import app
from testgrid.collect import collect_run, list_runs

runner = CliRunner()
REPO_ROOT = Path(__file__).resolve().parents[3]


# ── Helpers ──────────────────────────────────────────────────────────────────


def _write_stub(tmp_path: Path, name: str, content: str) -> Path:
    """Write an executable stub script to *tmp_path* and return its path."""
    stub = tmp_path / name
    stub.write_text(content)
    stub.chmod(0o755)
    return stub


def _scenario_yaml(tmp_path: Path, name: str, tags: str | None = None) -> Path:
    """Write a minimal scenario YAML to *tmp_path*.

    *tags* should be a YAML flow sequence string, e.g. ``"[suite-a, all]"``.
    """
    f = tmp_path / name
    f.parent.mkdir(parents=True, exist_ok=True)
    tags_line = f"tags: {tags}" if tags else "tags: []"
    # Use a resolve that works: the id is the stem.
    stem = name.replace(".yaml", "").replace(".yml", "")
    f.write_text(
        dedent(f"""\
        ---
        id: {stem}
        cluster:
          provider: kind
        product:
          chart: ./chart
          release: test
          namespace: default
        asserts: []
        {tags_line}
    """)
    )
    return f


def _setup_stub_project(
    tmp_path: Path,
    scenario_names: list[str],
    project_name: str = "testproj",
    suites_yaml: str | None = None,
) -> Path:
    """Create a stub project directory with helm-testgrid-matrix.yaml and scenarios.

    *suites_yaml*, if given, is a pre-indented ``suites:`` YAML block (e.g.
    ``"suites:\\n  suite-a: {tag_filter: [suite-a]}\\n"``) appended to the config.
    """
    proj = tmp_path / project_name
    scn_dir = proj / "chart-test" / "scenarios"
    scn_dir.mkdir(parents=True)

    # helm-testgrid-matrix.yaml
    config_text = f"project:\n  name: {project_name}\nscenarios_dir: chart-test/scenarios\n"
    if suites_yaml:
        config_text += suites_yaml
    (proj / "helm-testgrid-matrix.yaml").write_text(config_text)

    # chart dir
    (proj / "chart" / "templates").mkdir(parents=True)
    (proj / "chart" / "values.yaml").write_text("replicaCount: 1\n")

    # Scenario files — tags are YAML flow sequences
    for i, name in enumerate(scenario_names):
        _scenario_yaml(scn_dir, name, tags="[suite-a, all]" if i < 2 else "[suite-b, all]")

    return proj


def _setup_engine_stubs(
    tmp_path: Path,
    *,
    verify_exit: int = 0,
    result_status: str | None = "PASS",
) -> Path:
    """Create a stub engine scripts directory with all required scripts.

    Each script appends its name (and sometimes args) to an invocation log file.

    The default run-scenario.sh logs its invocation, then delegates to the
    dispatch-swarm.sh stub for compatibility with older tests in this file.
    Tests that need different scenario behavior should overwrite either stub
    after calling this function.
    """
    scripts_dir = tmp_path / "engine-stubs"
    scripts_dir.mkdir(exist_ok=True)

    log_file = tmp_path / "invocation.log"

    # verify.sh
    _write_stub(
        scripts_dir,
        "verify.sh",
        f"""\
#!/usr/bin/env bash
echo "verify.sh" >> {log_file}
exit {verify_exit}
""",
    )

    # cluster-up.sh
    _write_stub(
        scripts_dir,
        "cluster-up.sh",
        f"""\
#!/usr/bin/env bash
echo "cluster-up.sh CLUSTER_NAME=${{CLUSTER_NAME:-unset}}" >> {log_file}
exit 0
""",
    )

    # cluster-down.sh
    _write_stub(
        scripts_dir,
        "cluster-down.sh",
        f"""\
#!/usr/bin/env bash
echo "cluster-down.sh" >> {log_file}
exit 0
""",
    )

    # build-dashboard.sh
    _write_stub(
        scripts_dir,
        "build-dashboard.sh",
        f"""\
#!/usr/bin/env bash
echo "build-dashboard.sh" >> {log_file}
# Create a minimal dashboard dist for realism
mkdir -p "${{REPORTS_DIR:-/tmp}}/dist"
echo "<html>Dashboard</html>" > "${{REPORTS_DIR:-/tmp}}/dist/home.html"
exit 0
""",
    )

    # dispatch-swarm.sh — default: log and exit 0 (PASS)
    _write_stub(
        scripts_dir,
        "dispatch-swarm.sh",
        f"""\
#!/usr/bin/env bash
echo "dispatch-swarm.sh" >> {log_file}
exit 0
""",
    )

    # run-scenario.sh — default: log, delegate, write result.yaml
    # result_status="AUTO" means derive from dispatch exit code
    result_yaml_block = ""
    if result_status == "AUTO":
        result_yaml_block = """
# Write result.yaml based on dispatch exit code
SCENARIO_FILE="${1:-}"
if [ -n "$SCENARIO_FILE" ]; then
  SCENARIO_ID=$(grep '^id:' "$SCENARIO_FILE" | head -1 | sed 's/^id: *//')
  [ -n "$SCENARIO_ID" ] || SCENARIO_ID=$(basename "$SCENARIO_FILE" .yaml)
  TIMESTAMP=$(date +%Y%m%d-%H%M%S)
  BASE_DIR="${REPORTS_DIR:-/tmp}/scenario-${SCENARIO_ID}-${TIMESTAMP}"
  RESULT_DIR="$BASE_DIR"
  # Handle collision: append -1, -2, ... until free
  if [ -d "$RESULT_DIR" ]; then
    N=1
    while [ -d "${BASE_DIR}-${N}" ]; do N=$((N + 1)); done
    RESULT_DIR="${BASE_DIR}-${N}"
  fi
  mkdir -p "$RESULT_DIR"
  if [ $DISPATCH_EXIT -eq 0 ]; then
    echo "status: PASS" > "$RESULT_DIR/result.yaml"
  else
    echo "status: FAIL" > "$RESULT_DIR/result.yaml"
  fi
fi
"""
    elif result_status is not None:
        # Explicit status value
        result_yaml_block = f"""
# Write result.yaml with fixed status
SCENARIO_FILE="${{1:-}}"
if [ -n "$SCENARIO_FILE" ]; then
  SCENARIO_ID=$(grep '^id:' "$SCENARIO_FILE" | head -1 | sed 's/^id: *//')
  [ -n "$SCENARIO_ID" ] || SCENARIO_ID=$(basename "$SCENARIO_FILE" .yaml)
  TIMESTAMP=$(date +%Y%m%d-%H%M%S)
  BASE_DIR="${{REPORTS_DIR:-/tmp}}/scenario-${{SCENARIO_ID}}-${{TIMESTAMP}}"
  RESULT_DIR="$BASE_DIR"
  # Handle collision: append -1, -2, ... until free
  if [ -d "$RESULT_DIR" ]; then
    N=1
    while [ -d "${{BASE_DIR}}-${{N}}" ]; do N=$((N + 1)); done
    RESULT_DIR="${{BASE_DIR}}-${{N}}"
  fi
  mkdir -p "$RESULT_DIR"
  echo "status: {result_status}" > "$RESULT_DIR/result.yaml"
fi
"""

    _write_stub(
        scripts_dir,
        "run-scenario.sh",
        f"""\
#!/usr/bin/env bash
echo "run-scenario.sh $1" \\
  "KEEP_CLUSTER=${{KEEP_CLUSTER:-unset}}" \\
  "KEEP_ON_FAILURE=${{KEEP_ON_FAILURE:-unset}}" \\
  "CLUSTER_NAME=${{CLUSTER_NAME:-unset}}" >> {log_file}
export CTS_SCENARIOS="${{1:-}}"
bash "{scripts_dir / "dispatch-swarm.sh"}"
DISPATCH_EXIT=$?
{result_yaml_block}
exit $DISPATCH_EXIT
""",
    )

    return scripts_dir


def _setup_llm_mock(
    tmp_path: Path,
    *,
    output: str = "CHANGED FILE: templates/deployment.yaml\nfakeContent",
    increment_call_count: bool = True,
) -> Path:
    """Create a CTS_LLM_CMD mock script.

    The mock reads stdin (the fix prompt), writes a CHANGED FILE
    block to stdout, and (if *increment_call_count*) bumps a counter file.

    Returns path to the mock script (which is ``tmp_path / "llm-mock"``).
    """
    call_count_file = tmp_path / "llm-call-count.txt"

    content = dedent("""\
        #!/usr/bin/env bash
        # Mock LLM — reads stdin, writes output
        cat > /dev/null  # consume stdin
    """)

    if increment_call_count:
        content += dedent(f"""
            # Increment call count
            if [ -f "{call_count_file}" ]; then
                CNT=$(cat "{call_count_file}")
            else
                CNT=0
            fi
            CNT=$((CNT + 1))
            echo "$CNT" > "{call_count_file}"
        """)

    content += f"""
        cat <<'EOF'
        {output}
        EOF
        exit 0
    """

    return _write_stub(tmp_path, "llm-mock", content)


def _get_llm_call_count(tmp_path: Path) -> int:
    """Read the LLM call count file, or 0 if it doesn't exist."""
    cf = tmp_path / "llm-call-count.txt"
    if cf.exists():
        return int(cf.read_text().strip())
    return 0


def _read_invocation_log(tmp_path: Path) -> list[str]:
    """Read the invocation log as a list of lines."""
    log = tmp_path / "invocation.log"
    if log.exists():
        return log.read_text().strip().splitlines()
    return []


def _build_env(scripts_dir: Path, llm_mock: Path | None = None, **extra: str) -> dict[str, str]:
    """Build the test env dict with CTS_ENGINE_SCRIPTS_DIR and optional CTS_LLM_CMD."""
    env = os.environ.copy()
    env["CTS_ENGINE_SCRIPTS_DIR"] = str(scripts_dir)
    if llm_mock:
        env["CTS_LLM_CMD"] = str(llm_mock)
    for k, v in extra.items():
        env[k] = v
    return env


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-001: test --help exits 0 and lists all flags
# ═══════════════════════════════════════════════════════════════════════════════


class TestHelp:
    """VAL-TEST-001: test --help exits 0 and lists all flags."""

    def test_help_exits_zero(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert result.exit_code == 0

    def test_help_lists_suite(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--suite" in result.stdout

    def test_help_lists_max_fix_attempts(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--max-fix-attempts" in result.stdout

    def test_help_lists_no_fix(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--no-fix" in result.stdout

    def test_help_lists_rebuild_interval(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--rebuild-interval" in result.stdout

    def test_help_lists_parallelism(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--parallelism" in result.stdout

    def test_help_lists_cluster_name(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--cluster-name" in result.stdout

    def test_help_lists_keep_cluster(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--keep-cluster" in result.stdout

    def test_help_lists_project_dir(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--project-dir" in result.stdout

    def test_help_lists_reports_dir(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        assert "--reports-dir" in result.stdout

    def test_help_shows_defaults(self) -> None:
        result = runner.invoke(app, ["test", "--help"])
        stdout = result.stdout
        # Check some documented defaults are in the output
        assert "helm-testgrid-matrix-default" in stdout  # default cluster-name


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-002: verify.sh non-zero aborts, no cluster-up
# ═══════════════════════════════════════════════════════════════════════════════


class TestVerifyGate:
    """VAL-TEST-002: verify non-zero aborts with non-zero exit, no cluster-up."""

    def test_verify_failure_exits_nonzero(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=1)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code != 0

    def test_verify_failure_no_cluster_up_invoked(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=1)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        log = _read_invocation_log(tmp_path)
        assert "verify.sh" in [line.split()[0] if " " in line else line for line in log]
        # cluster-up.sh must NOT appear
        assert not any("cluster-up.sh" in line for line in log)

    def test_verify_success_proceeds_to_cluster_up(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code == 0
        log = _read_invocation_log(tmp_path)
        assert any("run-scenario.sh" in line for line in log)


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-003: cluster-up before scenarios, cluster-down after
# ═══════════════════════════════════════════════════════════════════════════════


class TestClusterLifecycle:
    """VAL-TEST-003: up before scenarios, down after."""

    def test_up_precedes_all_dispatches(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml", "scenario-b.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        log = _read_invocation_log(tmp_path)
        # Find indices
        up_idx = next(i for i, line in enumerate(log) if "run-scenario.sh" in line)
        down_idx = next(i for i, line in enumerate(log) if "cluster-down.sh" in line)
        assert up_idx < down_idx, "run-scenario.sh must come before cluster-down.sh"

    def test_down_after_all_dispatches(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml", "scenario-b.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        # fy2.7: --shared-cluster keeps the single up/down pair this test checks. The default
        # (one cluster for each scenario) puts a cluster-down between the dispatches.
        runner.invoke(
            app,
            [
                "test",
                "--shared-cluster",
                "--project-dir",
                str(proj),
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        log = _read_invocation_log(tmp_path)
        # cluster-down should appear in the log (it's in the finally block)
        assert any("cluster-down.sh" in line for line in log), f"No cluster-down in log: {log}"
        # cluster-down should appear after all dispatch calls and before
        # the final dashboard rebuild
        down_idx = next(i for i, line in enumerate(log) if "cluster-down.sh" in line)
        dispatch_indices = [i for i, line in enumerate(log) if "dispatch-swarm.sh" in line]
        if dispatch_indices:
            assert down_idx > max(dispatch_indices), (
                f"cluster-down should be after all dispatches, log: {log}"
            )


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-004: invalid --cluster-name rejected before subprocess
# ═══════════════════════════════════════════════════════════════════════════════


class TestClusterNameValidation:
    """VAL-TEST-004: invalid cluster-name rejected before any subprocess."""

    def test_invalid_name_rejected(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--cluster-name",
                "prod-cluster",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code != 0
        assert "prod-cluster" in result.stderr
        # No subprocess should have been invoked
        log = _read_invocation_log(tmp_path)
        assert len(log) == 0, f"Expected empty log, got: {log}"

    def test_valid_name_accepted(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--cluster-name",
                "helm-testgrid-matrix-custom-1",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 0
        log = _read_invocation_log(tmp_path)
        assert any("helm-testgrid-matrix-custom-1" in line for line in log)


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-005: scenario discovery honors --suite filter
# ═══════════════════════════════════════════════════════════════════════════════


class TestScenarioDiscovery:
    """VAL-TEST-005: suite filter and default-all discovery."""

    def _setup_dispatch_with_scenario_logging(self, tmp_path: Path, scripts_dir: Path) -> None:
        """Replace dispatch-swarm.sh with one that logs scenario paths."""
        log_file = tmp_path / "dispatch-scenarios.log"

        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh" >> {tmp_path}/invocation.log
            IFS=$'\\n' read -r -d '' -a ARR <<< "$CTS_SCENARIOS"
            for scn in "${{ARR[@]}}"; do
                echo "$scn" >> {log_file}
            done
            exit 0
        """)
        _write_stub(scripts_dir, "dispatch-swarm.sh", content)

    def test_default_all_scenarios(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(
            tmp_path, ["scenario-a.yaml", "scenario-b.yaml", "scenario-c.yaml"]
        )
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code == 0
        # Should discover all 3 scenarios
        log = _read_invocation_log(tmp_path)
        dispatch_count = sum(1 for line in log if "dispatch-swarm.sh" in line)
        assert dispatch_count == 3, (
            f"Expected 3 dispatch calls, got {dispatch_count} via log: {log}"
        )

    def test_suite_filter_runs_subset(self, tmp_path: Path) -> None:
        """--suite resolves via the config's tag_filter (helm-testgrid-matrix-z5m):
        the suite name is a lookup key, not a literal tag, so only scenarios
        whose tags intersect the suite's tag_filter are selected."""
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        self._setup_dispatch_with_scenario_logging(tmp_path, scripts)
        proj = _setup_stub_project(
            tmp_path,
            [
                "capability/a-scenario.yaml",
                "capability/b-scenario.yaml",
                "capability/c-scenario.yaml",
            ],
            suites_yaml="suites:\n  suite-a: {tag_filter: [suite-a]}\n",
        )
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--suite",
                "suite-a",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 0
        # Only the 2 scenarios tagged suite-a (of 3) should have been selected
        log = _read_invocation_log(tmp_path)
        dispatch_count = sum(1 for line in log if "dispatch-swarm.sh" in line)
        assert dispatch_count == 2, (
            f"Expected 2 dispatch calls (suite-a subset), got {dispatch_count} via log: {log}"
        )

    def test_suite_not_defined_dies(self, tmp_path: Path) -> None:
        """A suite absent from config's tag_filter must select zero scenarios
        by failing loudly, never by silently matching everything or nothing."""
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["capability/a-scenario.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--suite",
                "no-such-suite",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code != 0
        assert "no-such-suite" in result.output
        assert "not defined" in result.output

    def test_suite_filter_excludes_unparsable_scenario(self, tmp_path: Path) -> None:
        """A scenario that fails to parse must be excluded (with a warning),
        never included by the best-effort branch — that inverts the filter
        for exactly the files most likely to be broken."""
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        self._setup_dispatch_with_scenario_logging(tmp_path, scripts)
        proj = _setup_stub_project(
            tmp_path,
            ["capability/a-scenario.yaml", "capability/b-scenario.yaml"],
            suites_yaml="suites:\n  suite-a: {tag_filter: [suite-a]}\n",
        )
        # capability/a-scenario.yaml and b-scenario.yaml are both tagged
        # suite-a by _setup_stub_project; corrupt one so it fails to parse.
        broken = proj / "chart-test" / "scenarios" / "capability" / "a-scenario.yaml"
        broken.write_text("tags: [suite-a\nnot: valid: yaml: [[[")

        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--suite",
                "suite-a",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 0
        log = _read_invocation_log(tmp_path)
        dispatch_count = sum(1 for line in log if "dispatch-swarm.sh" in line)
        assert dispatch_count == 1, (
            f"Expected the unparsable scenario excluded (1 dispatch), got "
            f"{dispatch_count} via log: {log}"
        )
        assert "Skipping unparsable scenario" in result.output


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-006: PASS scenarios record, no LLM invocation
# ═══════════════════════════════════════════════════════════════════════════════


class TestPassNoLLM:
    """VAL-TEST-006: PASS records, no LLM call."""

    def test_pass_scenario_no_llm_call(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-pass.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code == 0
        # LLM should NOT have been called (scenario passes by default)
        assert _get_llm_call_count(tmp_path) == 0, "LLM called for passing scenario"

    def test_pass_shown_in_summary(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-pass.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code == 0
        assert "pass" in result.stdout.lower() or "PASS" in result.stdout


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-007: FAIL -> bounded fix loop; re-run PASS marks fixed
# ═══════════════════════════════════════════════════════════════════════════════


class TestFailFixLoop:
    """VAL-TEST-007 & VAL-TEST-008: bounded fix, fixed status, open status."""

    def _setup_fail_then_pass_dispatch(self, tmp_path: Path, scripts_dir: Path) -> None:
        """Create a dispatch stub that fails first, then passes."""
        counter_file = tmp_path / "dispatch-counter.txt"
        # Reset counter
        counter_file.write_text("0")

        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh" >> {tmp_path}/invocation.log
            if [ ! -f "{counter_file}" ]; then
                echo "1" > "{counter_file}"
                exit 1
            fi
            CNT=$(cat "{counter_file}")
            CNT=$((CNT + 1))
            echo "$CNT" > "{counter_file}"
            if [ "$CNT" -le 2 ]; then
                # Return 1 on first call, 0 on second+
                if [ "$CNT" -eq 1 ]; then
                    exit 1
                else
                    exit 0
                fi
            fi
            exit 0
        """)
        _write_stub(scripts_dir, "dispatch-swarm.sh", content)

    def _setup_always_fail_dispatch(self, tmp_path: Path, scripts_dir: Path) -> None:
        """Create a dispatch stub that always fails."""
        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh FAIL" >> {tmp_path}/invocation.log
            exit 1
        """)
        _write_stub(scripts_dir, "dispatch-swarm.sh", content)

    def test_fail_triggers_llm_fix(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status="AUTO")
        self._setup_fail_then_pass_dispatch(tmp_path, scripts)
        proj = _setup_stub_project(tmp_path, ["scenario-fix.yaml"])
        llm = _setup_llm_mock(tmp_path)
        reports_dir = tmp_path / "reports"
        env = _build_env(scripts, llm, REPORTS_DIR=str(reports_dir))

        # Pre-create recommendations.json so update_recommendation_status
        # can mark the rec as "fixed" after a successful re-run.
        rec_id = "rec-scenario-fix"
        reports_dir.mkdir(parents=True, exist_ok=True)
        rec_json = reports_dir / "recommendations.json"
        rec_json.write_text(
            json.dumps(
                {
                    "recommendations": [
                        {
                            "id": rec_id,
                            "scenario_id": "scenario-fix",
                            "category": "chart-fix",
                            "severity": "medium",
                            "title": "Test rec",
                            "detail": "",
                            "affected_objects": [],
                            "status": "open",
                            "run_refs": [],
                            "fix_prompt": "",
                            "created_at": "2026-01-01T00:00:00Z",
                            "updated_at": "2026-01-01T00:00:00Z",
                            "dismissed_reason": "",
                        }
                    ]
                },
                indent=2,
            )
        )

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(reports_dir)],
            env=env,
        )
        assert result.exit_code == 0
        # LLM should have been called at least once (first run fails)
        assert _get_llm_call_count(tmp_path) >= 1

        # VAL-TEST-007: recommendation must be marked "fixed" after
        # successful re-run PASS.
        updated_data = json.loads(rec_json.read_text())
        updated_rec = next((r for r in updated_data["recommendations"] if r["id"] == rec_id), None)
        assert updated_rec is not None, f"Recommendation {rec_id} not found"
        assert updated_rec["status"] == "fixed", (
            f"Expected status 'fixed', got '{updated_rec['status']}'"
        )

        # Summary should show the fixed count
        assert "Fixed:" in result.stdout
        assert "1" in result.stdout.split("Fixed:")[1].split("\n")[0]

    def test_fix_attempt_bounded_by_max_fix_attempts(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status="AUTO")
        self._setup_always_fail_dispatch(tmp_path, scripts)
        proj = _setup_stub_project(tmp_path, ["scenario-fail-forever.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--max-fix-attempts",
                "2",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 1, f"Exit with: {result.stderr}"
        # LLM called exactly max-fix-attempts times
        assert _get_llm_call_count(tmp_path) == 2, (
            f"Expected 2 LLM calls, got {_get_llm_call_count(tmp_path)}"
        )


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-009: failing scenario never aborts the matrix
# ═══════════════════════════════════════════════════════════════════════════════


class TestNoAbort:
    """VAL-TEST-009: all scenarios processed regardless of failures."""

    def test_all_scenarios_processed_despite_failures(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status="AUTO")

        # Always-fail dispatch
        counter_file = tmp_path / "dispatch-counter.txt"
        counter_file.write_text("0")

        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh" >> {tmp_path}/invocation.log
            CNT=$(cat "{counter_file}")
            CNT=$((CNT + 1))
            echo "$CNT" > "{counter_file}"
            # scenario-a passes, scenario-b fails, scenario-c passes
            if [ "$CNT" -eq 1 ]; then exit 0; fi
            if [ "$CNT" -eq 2 ]; then exit 1; fi
            if [ "$CNT" -eq 3 ]; then exit 0; fi
            exit 0
        """)
        _write_stub(scripts, "dispatch-swarm.sh", content)

        proj = _setup_stub_project(
            tmp_path, ["scenario-a.yaml", "scenario-b.yaml", "scenario-c.yaml"]
        )
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--max-fix-attempts",
                "1",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        # Should exit 0 (doesn't abort the matrix)
        assert result.exit_code == 0, f"Exit with: {result.stderr}"
        # All 3 scenarios should be processed (dispatch called 3 + fix attempts)
        cnt = int((tmp_path / "dispatch-counter.txt").read_text().strip())
        # scenario-a: 1 call (PASS), scenario-b: 1 + fix re-run = 2 calls, scenario-c: 1 call
        # Total: 4 calls
        assert cnt >= 4, f"Expected at least 4 dispatch calls, got {cnt}"


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-010: --no-fix guarantees zero CTS_LLM_CMD invocations
# ═══════════════════════════════════════════════════════════════════════════════


class TestNoFix:
    """VAL-TEST-010: --no-fix performs zero LLM invocations."""

    def test_no_fix_zero_llm_calls(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)

        # Always-fail dispatch
        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh FAIL" >> {tmp_path}/invocation.log
            exit 1
        """)
        _write_stub(scripts, "dispatch-swarm.sh", content)

        proj = _setup_stub_project(tmp_path, ["scenario-fail.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--no-fix",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        # Should complete (exit 0) — failures don't abort
        assert result.exit_code == 0, f"Exit with: {result.stderr}"
        # Zero LLM invocations
        assert _get_llm_call_count(tmp_path) == 0, (
            f"LLM called {_get_llm_call_count(tmp_path)} times with --no-fix"
        )

    def test_no_fix_shows_fail_in_summary(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)

        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh FAIL" >> {tmp_path}/invocation.log
            exit 1
        """)
        _write_stub(scripts, "dispatch-swarm.sh", content)

        proj = _setup_stub_project(tmp_path, ["scenario-fail.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--no-fix",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert "fail" in result.stdout.lower() or "FAIL" in result.stdout


# ═══════════════════════════════════════════════════════════════════════════════
# Regression: test must execute run-scenario.sh, not brief-only dispatch
# ═══════════════════════════════════════════════════════════════════════════════


class TestScenarioExecutionRegression:
    """The test loop must run scenarios and propagate real failures."""

    def test_run_scenario_failure_surfaces_in_summary(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        marker = tmp_path / "run-scenario-invoked.txt"
        reports_dir = tmp_path / "reports"

        content = dedent(f"""\
            #!/usr/bin/env bash
            set -euo pipefail

            scenario="${{1:?scenario path required}}"
            scenario_file="$(basename "$scenario")"
            scenario_id="${{scenario_file%.*}}"
            report_dir="${{REPORTS_DIR}}/scenario-${{scenario_id}}-20260704-000000"

            printf '%s KEEP_CLUSTER=%s KEEP_ON_FAILURE=%s\\n' \\
              "$scenario" \\
              "${{KEEP_CLUSTER:-unset}}" \\
              "${{KEEP_ON_FAILURE:-unset}}" >> "{marker}"
            mkdir -p "$report_dir/artifacts/logs"
            cat > "$report_dir/result.yaml" <<EOF
            scenario_id: $scenario_id
            status: FAIL
            asserts: []
            EOF
            exit 1
        """)
        _write_stub(scripts, "run-scenario.sh", content)

        proj = _setup_stub_project(tmp_path, ["scenario-fails.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(reports_dir))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--no-fix",
                "--reports-dir",
                str(reports_dir),
            ],
            env=env,
        )

        assert result.exit_code == 1, f"Exit: {result.exit_code}, stderr: {result.stderr}"
        assert marker.is_file(), "run-scenario.sh stub was not invoked"
        marker_text = marker.read_text()
        assert "scenario-fails.yaml" in marker_text
        assert "KEEP_CLUSTER=1" in marker_text
        assert "KEEP_ON_FAILURE=1" in marker_text
        assert re.search(r"PASS:\s+0", result.stdout), result.stdout
        assert re.search(r"FAIL:\s+1", result.stdout), result.stdout

        result_files = list(reports_dir.glob("run-*-test/scenario-scenario-fails-*/result.yaml"))
        assert result_files, "run-scenario.sh stub did not write result.yaml"
        assert "status: FAIL" in result_files[0].read_text()

    @pytest.mark.skipif(
        os.environ.get("CTS_LIVE_TESTS") != "1",
        reason="Set CTS_LIVE_TESTS=1 to run the live kind smoke test",
    )
    def test_live_kind_smoke_writes_real_result_yaml(self, tmp_path: Path) -> None:
        reports_dir = tmp_path / "reports"
        project_dir = REPO_ROOT / "examples" / "sample-product-chart"

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(project_dir),
                "--suite",
                "pr-subset",
                "--no-fix",
                "--cluster-name",
                "helm-testgrid-matrix-live-smoke",
                "--reports-dir",
                str(reports_dir),
            ],
        )

        assert result.exit_code == 0, f"Exit: {result.exit_code}\n{result.stdout}\n{result.stderr}"
        result_files = list(reports_dir.glob("run-*-test/scenario-*/result.yaml"))
        assert result_files, f"No result.yaml files written under {reports_dir}"

        statuses = {
            match.group(1)
            for path in result_files
            if (match := re.search(r"^status:\s*(PASS|FAIL|SKIP)$", path.read_text(), re.M))
        }
        assert statuses
        assert statuses <= {"PASS", "FAIL", "SKIP"}


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-011: progressive dashboard rebuild
# ═══════════════════════════════════════════════════════════════════════════════


class TestProgressiveRebuild:
    """VAL-TEST-011: dashboard rebuilt every --rebuild-interval + final."""

    def test_rebuild_every_n_and_final(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, [f"scenario-{i}.yaml" for i in range(7)])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--rebuild-interval",
                "3",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 0
        log = _read_invocation_log(tmp_path)
        rebuild_count = sum(1 for line in log if "build-dashboard.sh" in line)
        # floor(7/3) + 1 final = 2 + 1 = 3
        assert rebuild_count == 3, f"Expected 3 rebuild calls, got {rebuild_count} in log: {log}"

    def test_rebuild_default_interval(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, [f"scenario-{i}.yaml" for i in range(2)])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 0
        log = _read_invocation_log(tmp_path)
        rebuild_count = sum(1 for line in log if "build-dashboard.sh" in line)
        # With 2 scenarios and default interval 5, floor(2/5)=0 + 1 final = 1
        assert rebuild_count >= 1, f"Expected at least 1 rebuild, got {rebuild_count}"


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-012: --keep-cluster skips teardown
# ═══════════════════════════════════════════════════════════════════════════════


class TestKeepCluster:
    """VAL-TEST-012: --keep-cluster skips cluster-down."""

    def test_keep_cluster_no_teardown(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--keep-cluster",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 0
        log = _read_invocation_log(tmp_path)
        assert not any("cluster-down.sh" in line for line in log), (
            f"cluster-down triggered despite --keep-cluster: {log}"
        )

    def test_without_keep_cluster_teardown(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 0
        log = _read_invocation_log(tmp_path)
        assert any("cluster-down.sh" in line for line in log), f"No teardown: {log}"


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-013: teardown runs on error via try/finally
# ═══════════════════════════════════════════════════════════════════════════════


class TestTeardownOnError:
    """VAL-TEST-013: cluster-down runs even on mid-loop error."""

    def test_teardown_on_dispatch_error(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)

        # A dispatch that throws an error (exit 127 = command not found-like)
        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh" >> {tmp_path}/invocation.log
            # Simulate an unexpected error that causes issues
            exit 2
        """)
        _write_stub(scripts, "dispatch-swarm.sh", content)

        proj = _setup_stub_project(tmp_path, ["scenario-err.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--no-fix",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        # Even on dispatch failure (exit 2), the loop should complete
        # and cluster-down should still be invoked
        log = _read_invocation_log(tmp_path)
        assert any("cluster-down.sh" in line for line in log), (
            f"cluster-down not invoked on error: {log}"
        )

    def test_teardown_on_keep_cluster_not_run(self, tmp_path: Path) -> None:
        """Even with error, --keep-cluster should suppress teardown."""
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)

        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh" >> {tmp_path}/invocation.log
            exit 2
        """)
        _write_stub(scripts, "dispatch-swarm.sh", content)

        proj = _setup_stub_project(tmp_path, ["scenario-err.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--no-fix",
                "--keep-cluster",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        log = _read_invocation_log(tmp_path)
        assert not any("cluster-down.sh" in line for line in log), (
            f"cluster-down triggered despite --keep-cluster + error: {log}"
        )


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-014: Each fix attempt appends history.json entry
# ═══════════════════════════════════════════════════════════════════════════════


class TestHistoryJson:
    """VAL-TEST-014: history.json per fix attempt."""

    def _setup_fail_dispatch_for_history(self, tmp_path: Path, scripts_dir: Path) -> None:
        """Create a dispatch stub that fails so fix is attempted."""
        counter_file = tmp_path / "dispatch-counter.txt"
        counter_file.write_text("0")

        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh" >> {tmp_path}/invocation.log
            CNT=$(cat "{counter_file}")
            CNT=$((CNT + 1))
            echo "$CNT" > "{counter_file}"
            # First call: FAIL; second call: PASS (so fix "works")
            if [ "$CNT" -eq 1 ]; then exit 1; else exit 0; fi
        """)
        _write_stub(scripts_dir, "dispatch-swarm.sh", content)

    def test_history_json_created_with_entry(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status="AUTO")
        self._setup_fail_dispatch_for_history(tmp_path, scripts)
        proj = _setup_stub_project(tmp_path, ["scenario-history.yaml"])
        llm = _setup_llm_mock(
            tmp_path,
            output=(
                "CHANGED FILE: templates/deployment.yaml\napiVersion: apps/v1\nkind: Deployment\n"
            ),
        )
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--max-fix-attempts",
                "2",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )
        assert result.exit_code == 0

        # VAL-TEST-014: history.json must exist with at least one entry
        # after a fix attempt. No fallback pass path.
        reports_dir = tmp_path / "reports"
        rec_id = "rec-scenario-history"
        hist_file = reports_dir / "fixes" / rec_id / "history.json"

        fixes_dir = reports_dir / "fixes"
        fixes_contents = (
            list(fixes_dir.rglob("*")) if fixes_dir.exists() else "fixes dir does not exist"
        )
        assert hist_file.is_file(), (
            f"Expected history.json at {hist_file}, but file not found.\n"
            f"Contents of fixes dir: {fixes_contents}"
        )

        hist = json.loads(hist_file.read_text())
        assert len(hist) >= 1, f"Expected at least 1 history entry, got {len(hist)}"
        entry = hist[0]
        assert "timestamp" in entry, f"Missing 'timestamp' in history entry: {entry}"
        assert "action" in entry, f"Missing 'action' in history entry: {entry}"
        assert entry["action"] == "fix_attempt", (
            f"Expected action 'fix_attempt', got '{entry['action']}'"
        )


# ═══════════════════════════════════════════════════════════════════════════════
# VAL-TEST-015: summary at completion
# ═══════════════════════════════════════════════════════════════════════════════


class TestSummary:
    """VAL-TEST-015: summary includes total, pass, fail, fixed, open, dashboard."""

    def test_summary_has_total(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml", "scenario-b.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code == 0
        stdout = result.stdout
        # The summary should mention total count
        assert re.search(r"(?i)total", stdout), f"No 'total' in summary: {stdout}"
        # Should mention PASS
        assert "PASS" in stdout or "pass" in stdout.lower()

    def test_summary_has_dashboard_path(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-a.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code == 0
        stdout = result.stdout
        # Dashboard path should appear
        assert "dashboard" in stdout.lower() or "dist" in stdout, (
            f"No dashboard path in summary: {stdout}"
        )

    def test_summary_numbers_consistent(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-pass.yaml", "scenario-pass2.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code == 0, f"Exit: {result.exit_code}, stderr: {result.stderr}"
        stdout = result.stdout

        # VAL-TEST-015: verify numeric consistency in the summary.
        # Extract numbers from the summary block.
        total_match = re.search(r"Total\s+scenarios:\s+(\d+)", stdout, re.IGNORECASE)
        pass_match = re.search(r"PASS:\s+(\d+)", stdout)
        fail_match = re.search(r"FAIL:\s+(\d+)", stdout)
        fixed_match = re.search(r"Fixed:\s+(\d+)", stdout)
        open_match = re.search(r"Open:\s+(\d+)", stdout)

        assert total_match is not None, f"No 'Total scenarios' in summary:\n{stdout}"
        assert pass_match is not None, f"No 'PASS' in summary:\n{stdout}"
        assert fail_match is not None, f"No 'FAIL' in summary:\n{stdout}"
        assert fixed_match is not None, f"No 'Fixed' in summary:\n{stdout}"
        assert open_match is not None, f"No 'Open' in summary:\n{stdout}"

        total = int(total_match.group(1))
        pass_count = int(pass_match.group(1))
        fail_count = int(fail_match.group(1))
        fixed_count = int(fixed_match.group(1))
        open_count = int(open_match.group(1))

        # Invariant: pass + fail == total
        assert pass_count + fail_count == total, (
            f"pass ({pass_count}) + fail ({fail_count}) != total ({total})"
        )

        # Invariant: fixed + open <= fail
        assert fixed_count + open_count <= fail_count, (
            f"fixed ({fixed_count}) + open ({open_count}) > fail ({fail_count})"
        )


# ═══════════════════════════════════════════════════════════════════════════════
# Plan 011: Artifact-authoritative verdicts
# ═══════════════════════════════════════════════════════════════════════════════


class TestArtifactVerdicts:
    """Plan 011: test and fix derive verdicts from result.yaml, never exit codes."""

    def test_false_green_kill_exit_zero_with_fail_status(self, tmp_path: Path) -> None:
        """Stub exits 0 AND writes status: FAIL → summary reports 1 failed, 0 passed."""
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status="FAIL")
        proj = _setup_stub_project(tmp_path, ["scenario-false-green.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--reports-dir",
                str(tmp_path / "reports"),
                "--no-fix",
            ],
            env=env,
        )
        assert result.exit_code == 1
        stdout = result.stdout

        # Must report 1 failed, 0 passed (old behavior would report 1 passed)
        fail_match = re.search(r"FAIL:\s+(\d+)", stdout)
        pass_match = re.search(r"PASS:\s+(\d+)", stdout)
        assert fail_match and int(fail_match.group(1)) == 1, f"Expected 1 FAIL, stdout:\n{stdout}"
        assert pass_match and int(pass_match.group(1)) == 0, f"Expected 0 PASS, stdout:\n{stdout}"

    def test_honest_skip_no_fix_loop(self, tmp_path: Path) -> None:
        """Stub exits 0, writes status: SKIP → 1 skipped, 0 passed, 0 failed,
        fix sub-loop NOT entered.
        """
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status="SKIP")
        proj = _setup_stub_project(tmp_path, ["scenario-skip.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports")],
            env=env,
        )
        assert result.exit_code == 0
        stdout = result.stdout

        # Must report 1 skipped, 0 passed, 0 failed
        skip_match = re.search(r"Skipped:\s+(\d+)", stdout)
        pass_match = re.search(r"PASS:\s+(\d+)", stdout)
        fail_match = re.search(r"FAIL:\s+(\d+)", stdout)
        assert skip_match and int(skip_match.group(1)) == 1, (
            f"Expected 1 Skipped, stdout:\n{stdout}"
        )
        assert pass_match and int(pass_match.group(1)) == 0, f"Expected 0 PASS, stdout:\n{stdout}"
        assert fail_match and int(fail_match.group(1)) == 0, f"Expected 0 FAIL, stdout:\n{stdout}"

        # LLM should NOT have been called (no fix loop for SKIP)
        assert _get_llm_call_count(tmp_path) == 0, "Fix loop should not run for SKIP"

    def test_cloud_honesty_authored_not_pass(self, tmp_path: Path) -> None:
        """Scenario with cluster.provider: gke; stub exits 0, writes nothing →
        1 authored, 0 passed.
        """
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status=None)  # No result.yaml
        # Create cloud scenario
        proj = tmp_path / "testproj"
        proj.mkdir()
        config_yaml = proj / "helm-testgrid-matrix.yaml"
        config_yaml.write_text("project_name: test\n")
        chart_test = proj / "chart-test"
        chart_test.mkdir()
        chart_dir = chart_test / "chart"
        chart_dir.mkdir()
        (chart_dir / "Chart.yaml").write_text("name: test\nversion: 0.1.0\n")
        scn_dir = chart_test / "scenarios"
        scn_dir.mkdir()
        cloud_scenario = scn_dir / "cloud-gke.yaml"
        cloud_scenario.write_text("id: cloud-gke\ncluster:\n  provider: gke\n")

        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--reports-dir",
                str(tmp_path / "reports"),
                "--no-fix",
            ],
            env=env,
        )
        assert result.exit_code == 0
        stdout = result.stdout

        # Must report 1 authored, 0 passed
        authored_match = re.search(r"Authored \(cloud\):\s+(\d+)", stdout)
        pass_match = re.search(r"PASS:\s+(\d+)", stdout)
        assert authored_match and int(authored_match.group(1)) == 1, (
            f"Expected 1 Authored, stdout:\n{stdout}"
        )
        assert pass_match and int(pass_match.group(1)) == 0, f"Expected 0 PASS, stdout:\n{stdout}"

    def test_no_artifact_is_fail(self, tmp_path: Path) -> None:
        """Non-cloud scenario, stub exits 0, writes nothing → 1 failed
        with 'no result.yaml written'.
        """
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status=None)  # No result.yaml
        proj = _setup_stub_project(tmp_path, ["scenario-no-artifact.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--reports-dir",
                str(tmp_path / "reports"),
                "--no-fix",
            ],
            env=env,
        )
        assert result.exit_code == 1
        stdout = result.stdout

        # Must report 1 failed with specific message
        assert "FAIL (no result.yaml written)" in stdout, (
            f"Expected 'no result.yaml written', stdout:\n{stdout}"
        )
        fail_match = re.search(r"FAIL:\s+(\d+)", stdout)
        pass_match = re.search(r"PASS:\s+(\d+)", stdout)
        assert fail_match and int(fail_match.group(1)) == 1, f"Expected 1 FAIL, stdout:\n{stdout}"
        assert pass_match and int(pass_match.group(1)) == 0, f"Expected 0 PASS, stdout:\n{stdout}"

    def test_fix_subloop_skip_not_fixed(self, tmp_path: Path) -> None:
        """First run FAIL, re-run SKIP → NOT fixed; re-run PASS → fixed."""
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0, result_status="AUTO")

        # Dispatch: first call FAIL, second SKIP, third PASS
        counter_file = tmp_path / "dispatch-counter.txt"
        counter_file.write_text("0")
        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "dispatch-swarm.sh" >> {tmp_path}/invocation.log
            CNT=$(cat "{counter_file}")
            CNT=$((CNT + 1))
            echo "$CNT" > "{counter_file}"
            if [ "$CNT" -eq 1 ]; then
                exit 1  # FAIL
            elif [ "$CNT" -eq 2 ]; then
                # SKIP: exit 0 but create result.yaml with SKIP
                # Actually AUTO mode will write PASS for exit 0, so we need a custom stub
                # Let me rewrite run-scenario.sh instead
                exit 0
            else
                exit 0  # PASS
            fi
        """)
        _write_stub(scripts, "dispatch-swarm.sh", content)

        # Override run-scenario.sh to write SKIP on second run
        log_file = tmp_path / "invocation.log"
        content = dedent(f"""\
            #!/usr/bin/env bash
            echo "run-scenario.sh $1" \\
              "KEEP_CLUSTER=${{KEEP_CLUSTER:-unset}}" \\
              "KEEP_ON_FAILURE=${{KEEP_ON_FAILURE:-unset}}" >> {log_file}
            export CTS_SCENARIOS="${{1:-}}"
            bash "{scripts / "dispatch-swarm.sh"}"
            DISPATCH_EXIT=$?
            
            # Write result.yaml based on dispatch exit and call count
            SCENARIO_FILE="${{1:-}}"
            if [ -n "$SCENARIO_FILE" ]; then
              SCENARIO_ID=$(grep '^id:' "$SCENARIO_FILE" | head -1 | \\
                sed 's/^id: *//')
              [ -n "$SCENARIO_ID" ] || \\
                SCENARIO_ID=$(basename "$SCENARIO_FILE" .yaml)
              TIMESTAMP=$(date +%Y%m%d-%H%M%S)
              BASE_DIR="${{REPORTS_DIR:-/tmp}}/scenario-${{SCENARIO_ID}}-${{TIMESTAMP}}"
              RESULT_DIR="$BASE_DIR"
              # Handle collision: append -1, -2, ... until free
              if [ -d "$RESULT_DIR" ]; then
                N=1
                while [ -d "${{BASE_DIR}}-${{N}}" ]; do N=$((N + 1)); done
                RESULT_DIR="${{BASE_DIR}}-${{N}}"
              fi
              mkdir -p "$RESULT_DIR"
              CNT=$(cat "{counter_file}")
              if [ "$CNT" -eq 2 ]; then
                echo "status: SKIP" > "$RESULT_DIR/result.yaml"
              elif [ $DISPATCH_EXIT -eq 0 ]; then
                echo "status: PASS" > "$RESULT_DIR/result.yaml"
              else
                echo "status: FAIL" > "$RESULT_DIR/result.yaml"
              fi
            fi
        """)
        _write_stub(scripts, "run-scenario.sh", content)

        proj = _setup_stub_project(tmp_path, ["scenario-skip-not-fixed.yaml"])
        llm = _setup_llm_mock(tmp_path)
        env = _build_env(scripts, llm, REPORTS_DIR=str(tmp_path / "reports"))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--reports-dir",
                str(tmp_path / "reports"),
                "--max-fix-attempts",
                "2",
            ],
            env=env,
        )
        assert result.exit_code == 0
        stdout = result.stdout

        # First re-run should report SKIP (not fixed)
        assert "Re-run SKIP" in stdout, f"Expected 'Re-run SKIP', stdout:\n{stdout}"
        # Second re-run should report PASS (fixed)
        assert "Re-run PASS" in stdout, f"Expected 'Re-run PASS', stdout:\n{stdout}"
        # Final status: 1 fixed
        fixed_match = re.search(r"Fixed:\s+(\d+)", stdout)
        assert fixed_match and int(fixed_match.group(1)) == 1, (
            f"Expected 1 Fixed, stdout:\n{stdout}"
        )


# ═══════════════════════════════════════════════════════════════════════════════
# test runs are dashboard-visible runs; reports-dir precedence matches dashboard
# ═══════════════════════════════════════════════════════════════════════════════


class TestRunVisibility:
    def test_test_run_is_listed_and_collected_by_dashboard(self, tmp_path: Path) -> None:
        """Old code wrote ``scenario-*`` dirs straight into the reports root with no
        ``run-meta.yaml``, so ``list_runs`` (the dashboard's run listing) never saw them.
        """
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        # Real run-scenario.sh result.yaml carries scenario_id; the default stub omits it.
        _write_stub(
            scripts,
            "run-scenario.sh",
            dedent("""\
                #!/usr/bin/env bash
                id="$(basename "$1" .yaml)"
                d="${REPORTS_DIR}/scenario-${id}-20260704-000000"
                mkdir -p "$d"
                printf 'scenario_id: %s\\nstatus: PASS\\nasserts: []\\n' "$id" > "$d/result.yaml"
            """),
        )
        proj = _setup_stub_project(tmp_path, ["scenario-pass.yaml"])
        env = _build_env(scripts, _setup_llm_mock(tmp_path))
        reports = tmp_path / "reports"

        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--no-fix", "--reports-dir", str(reports)],
            env=env,
        )
        assert result.exit_code == 0, result.stdout

        runs = list_runs(reports)
        assert len(runs) == 1
        assert re.fullmatch(r"run-\d{8}-\d{6}-test", runs[0])
        run = collect_run(reports, runs[0])
        assert run.project_name == "testproj"
        assert run.suite == "all"
        assert [(s.id, s.status) for s in run.scenarios] == [("scenario-pass", "PASS")]

    def test_test_run_without_reports_flag_uses_project_reports(self, tmp_path: Path) -> None:
        """Old ``test`` resolver ignored the project, so with no ``--reports-dir`` it wrote
        to ``<repo>/reports`` while the dashboard read ``<project>/chart-test/reports``.
        """
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-pass.yaml"])
        env = _build_env(scripts, _setup_llm_mock(tmp_path))
        env.pop("REPORTS_DIR", None)

        result = runner.invoke(app, ["test", "--project-dir", str(proj), "--no-fix"], env=env)
        assert result.exit_code == 0, result.stdout
        assert len(list_runs(proj / "chart-test" / "reports")) == 1

    def test_test_from_subdirectory_writes_to_project_reports(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """``test`` resolves the project by walking up to the marker, and the default
        reports dir follows the *resolved* project, not the current directory."""
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(tmp_path, ["scenario-pass.yaml"])
        env = _build_env(scripts, _setup_llm_mock(tmp_path))
        env.pop("REPORTS_DIR", None)
        env.pop("PROJECT_DIR", None)
        monkeypatch.delenv("PROJECT_DIR", raising=False)
        sub = proj / "chart" / "templates"
        monkeypatch.chdir(sub)

        result = runner.invoke(app, ["test", "--no-fix"], env=env)

        assert result.exit_code == 0, result.stdout
        assert len(list_runs(proj / "chart-test" / "reports")) == 1
        assert not (sub / "reports").exists()

    def test_test_without_project_exits_2_and_creates_no_run_dir(
        self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        empty = tmp_path / "empty"
        empty.mkdir()
        monkeypatch.chdir(empty)
        monkeypatch.delenv("PROJECT_DIR", raising=False)
        monkeypatch.delenv("REPORTS_DIR", raising=False)
        engine_runs = sorted(p.name for p in (REPO_ROOT / "reports").glob("run-*"))

        result = runner.invoke(app, ["test"])

        assert result.exit_code == 2
        assert "helm-testgrid-matrix init" in result.output
        assert not list(tmp_path.rglob("run-*"))
        assert sorted(p.name for p in (REPO_ROOT / "reports").glob("run-*")) == engine_runs

    def test_unknown_suite_lists_defined_suites(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=0)
        proj = _setup_stub_project(
            tmp_path,
            ["scenario-a.yaml"],
            suites_yaml=(
                "suites:\n  pr-subset: {tag_filter: [suite-a]}\n"
                "  nightly-full: {tag_filter: [all]}\n"
            ),
        )
        env = _build_env(scripts, _setup_llm_mock(tmp_path))

        result = runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--suite",
                "nope",
                "--reports-dir",
                str(tmp_path / "reports"),
            ],
            env=env,
        )

        assert result.exit_code == 1
        assert "suite 'nope' not defined or has empty tag_filter in" in result.output
        assert "Defined suites: pr-subset, nightly-full." in result.output

    @pytest.mark.parametrize("module", [test_cmd, fix_cmd])
    def test_reports_dir_precedence_matches_dashboard(
        self, module: object, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Old ``test``/``fix`` resolvers took only ``explicit``: the project's
        ``chart-test/reports`` was never consulted, diverging from the dashboard.
        """
        proj = tmp_path / "proj"
        (proj / "chart-test").mkdir(parents=True)
        resolve = module._resolve_reports_dir  # type: ignore[attr-defined]
        monkeypatch.delenv("REPORTS_DIR", raising=False)
        monkeypatch.delenv("PROJECT_DIR", raising=False)
        monkeypatch.chdir(tmp_path)

        explicit = str(tmp_path / "explicit")
        for env_reports in (None, str(tmp_path / "env")):
            if env_reports:
                monkeypatch.setenv("REPORTS_DIR", env_reports)
            assert resolve(explicit, str(proj)).resolve() == Path(explicit).resolve()
        assert resolve(None, str(proj)).resolve() == Path(env_reports).resolve()  # type: ignore[arg-type]
        monkeypatch.delenv("REPORTS_DIR")
        assert resolve(None, str(proj)) == proj.resolve() / "chart-test" / "reports"
        monkeypatch.setenv("PROJECT_DIR", str(proj))
        assert resolve(None, None) == proj.resolve() / "chart-test" / "reports"
        assert resolve(None, None) == dashboard_cmd._resolve_reports_dir(None, None)
        monkeypatch.delenv("PROJECT_DIR")
        assert resolve(None, None) == REPO_ROOT / "reports"


# ═══════════════════════════════════════════════════════════════════════════════
# fy2.7: one cluster per scenario run by default, one shared cluster with --shared-cluster
# ═══════════════════════════════════════════════════════════════════════════════

_SHARE_NOTE = "NOTE: all scenarios share one cluster. A result can depend on an earlier scenario."
_LIFECYCLE = ("cluster-up.sh", "run-scenario.sh", "cluster-down.sh")


def _lifecycle(tmp_path: Path) -> list[str]:
    """Names of the cluster and scenario script calls, in call order."""
    names = [line.split()[0] for line in _read_invocation_log(tmp_path)]
    return [n for n in names if n in _LIFECYCLE]


def _run_test(tmp_path: Path, scripts: Path, scenarios: list[str], *args: str, **env_extra: str):
    proj = _setup_stub_project(tmp_path, scenarios)
    env = _build_env(
        scripts, _setup_llm_mock(tmp_path), REPORTS_DIR=str(tmp_path / "reports"), **env_extra
    )
    return runner.invoke(
        app,
        ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports"), *args],
        env=env,
    )


class TestClusterPerScenario:
    """Default: one cluster per run. --shared-cluster: one cluster, NOTE on stderr."""

    SHARED = ["run-scenario.sh", "run-scenario.sh", "cluster-down.sh"]
    ISOLATED = ["run-scenario.sh", "cluster-down.sh"] * 2

    def test_default_gives_each_scenario_its_own_cluster(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        result = _run_test(tmp_path, scripts, ["a.yaml", "b.yaml"])
        assert result.exit_code == 0, result.stderr
        assert _lifecycle(tmp_path) == self.ISOLATED
        assert _SHARE_NOTE not in result.stderr

    def test_isolate_flag_is_the_default(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        result = _run_test(tmp_path, scripts, ["a.yaml", "b.yaml"], "--isolate")
        assert result.exit_code == 0, result.stderr
        assert _lifecycle(tmp_path) == self.ISOLATED

    def test_shared_cluster_shares_one_cluster_and_says_so_once(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        result = _run_test(tmp_path, scripts, ["a.yaml", "b.yaml"], "--shared-cluster")
        assert result.exit_code == 0, result.stderr
        assert _lifecycle(tmp_path) == self.SHARED
        assert result.stderr.count(_SHARE_NOTE) == 1

    def test_one_scenario_has_nothing_to_share(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        result = _run_test(tmp_path, scripts, ["a.yaml"], "--shared-cluster")
        assert _lifecycle(tmp_path) == ["run-scenario.sh", "cluster-down.sh"]
        assert _SHARE_NOTE not in result.stderr

    def test_failing_scenario_is_torn_down_and_next_still_runs(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, result_status="AUTO")
        _write_stub(
            scripts,
            "dispatch-swarm.sh",
            f"#!/usr/bin/env bash\necho dispatch-swarm.sh >> {tmp_path}/invocation.log\nexit 1\n",
        )
        result = _run_test(tmp_path, scripts, ["a.yaml", "b.yaml"], "--no-fix")
        assert result.exit_code == 1
        assert _lifecycle(tmp_path) == self.ISOLATED

    @pytest.mark.parametrize("flags", [[], ["--shared-cluster"]])
    def test_never_runs_cluster_up(self, tmp_path: Path, flags: list[str]) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        result = _run_test(tmp_path, scripts, ["a.yaml", "b.yaml"], *flags)
        assert result.exit_code == 0, result.stderr
        assert "cluster-up.sh" not in _lifecycle(tmp_path)

    @staticmethod
    def _stub_failing_run(tmp_path: Path, scripts: Path, stage: str) -> None:
        """run-scenario.sh stub: write a FAIL result.yaml with *stage*, exit 1."""
        _write_stub(
            scripts,
            "run-scenario.sh",
            dedent(f"""\
                #!/usr/bin/env bash
                echo "run-scenario.sh $1" >> {tmp_path}/invocation.log
                ID=$(grep '^id:' "$1" | head -1 | sed 's/^id: *//')
                D="$REPORTS_DIR/scenario-$ID-$(date +%Y%m%d-%H%M%S)-$$"
                mkdir -p "$D"
                printf 'status: FAIL\\nfail_stage: {stage}\\n' > "$D/result.yaml"
                exit 1
            """),
        )

    def test_cluster_up_failure_in_run_scenario_fails_without_fix(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        _write_stub(
            scripts,
            "cluster-up.sh",
            f"#!/usr/bin/env bash\necho cluster-up.sh >> {tmp_path}/invocation.log\nexit 1\n",
        )
        self._stub_failing_run(tmp_path, scripts, "cluster-up")
        result = _run_test(tmp_path, scripts, ["a.yaml", "b.yaml"])
        assert result.exit_code == 1
        assert _lifecycle(tmp_path) == self.ISOLATED
        assert "FAIL:               2" in result.stdout
        assert "cluster-up failed: skipping fix attempts" in result.stdout
        assert "entering fix sub-loop" not in result.stdout
        assert _get_llm_call_count(tmp_path) == 0

    def test_other_fail_stage_still_enters_fix_loop(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        self._stub_failing_run(tmp_path, scripts, "product-install")
        result = _run_test(tmp_path, scripts, ["a.yaml"], "--max-fix-attempts", "1")
        assert result.exit_code == 1
        assert "entering fix sub-loop" in result.stdout
        assert _get_llm_call_count(tmp_path) == 1

    @pytest.mark.parametrize("flags", [[], ["--shared-cluster"]])
    def test_cluster_name_from_env_reaches_every_call(
        self, tmp_path: Path, flags: list[str]
    ) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        for name in _LIFECYCLE:
            _write_stub(
                scripts,
                name,
                f'#!/usr/bin/env bash\necho "{name} $CLUSTER_NAME" >> {tmp_path}/invocation.log\n',
            )
        _run_test(
            tmp_path, scripts, ["a.yaml", "b.yaml"], *flags, "--no-fix",
            CLUSTER_NAME="helm-testgrid-matrix-fromenv",
        )  # fmt: skip
        calls = [
            line.split() for line in _read_invocation_log(tmp_path) if line.split()[0] in _LIFECYCLE
        ]
        assert len(calls) == len(self.SHARED if flags else self.ISOLATED)
        assert {c[1] for c in calls} == {"helm-testgrid-matrix-fromenv"}

    def test_fix_rerun_gets_its_own_cluster(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path, result_status="AUTO")
        counter = tmp_path / "dispatch-counter.txt"
        counter.write_text("0")
        _write_stub(
            scripts,
            "dispatch-swarm.sh",
            dedent(f"""\
                #!/usr/bin/env bash
                echo dispatch-swarm.sh >> {tmp_path}/invocation.log
                CNT=$(( $(cat "{counter}") + 1 ))
                echo "$CNT" > "{counter}"
                # first run fails, the fix re-run passes
                [ "$CNT" -ge 2 ]
            """),
        )
        result = _run_test(tmp_path, scripts, ["a.yaml"], "--max-fix-attempts", "1")
        assert result.exit_code == 0, result.stderr
        assert _lifecycle(tmp_path) == self.ISOLATED

    def test_keep_cluster_keeps_only_the_last_scenario(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        _run_test(tmp_path, scripts, ["a.yaml", "b.yaml"], "--keep-cluster")
        assert _lifecycle(tmp_path) == ["run-scenario.sh", "cluster-down.sh", "run-scenario.sh"]

    def test_shared_cluster_keep_cluster_keeps_the_shared_cluster(self, tmp_path: Path) -> None:
        scripts = _setup_engine_stubs(tmp_path)
        _run_test(tmp_path, scripts, ["a.yaml", "b.yaml"], "--shared-cluster", "--keep-cluster")
        assert _lifecycle(tmp_path) == ["run-scenario.sh", "run-scenario.sh"]


# ═══════════════════════════════════════════════════════════════════════════════
# 4du: tear down each cluster with the cluster.provider of the scenario that made it
# ═══════════════════════════════════════════════════════════════════════════════


class TestTeardownProvider:
    """cluster-down.sh gets PROVIDER from the scenario, not from a ``test`` flag."""

    @staticmethod
    def _run(tmp_path: Path, providers: list[str | None], *args: str):
        """Run ``test`` on scenarios a, b, ... with the given providers (None: no provider).

        Returns the PROVIDER values of the cluster-down.sh calls, in call order.
        """
        scripts = _setup_engine_stubs(tmp_path)
        down_log = tmp_path / "down-provider.log"
        _write_stub(
            scripts,
            "cluster-down.sh",
            f'#!/usr/bin/env bash\necho "$PROVIDER" >> {down_log}\nexit 0\n',
        )
        proj = _setup_stub_project(tmp_path, [])
        for i, provider in enumerate(providers):
            f = _scenario_yaml(proj / "chart-test" / "scenarios", f"{chr(97 + i)}.yaml")
            old = "cluster:\n  provider: kind\n"
            new = "cluster: {}\n" if provider is None else f"cluster:\n  provider: {provider}\n"
            f.write_text(f.read_text().replace(old, new))
        env = _build_env(scripts, _setup_llm_mock(tmp_path), PROVIDER="ambient-not-used")
        result = runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(tmp_path / "reports"), *args],
            env=env,
        )
        assert result.exit_code == 0, result.stderr
        return down_log.read_text().split() if down_log.exists() else []

    def test_isolate_tears_down_each_cluster_with_its_provider(self, tmp_path: Path) -> None:
        assert self._run(tmp_path, ["kind", "k3d"]) == ["kind", "k3d"]

    def test_shared_cluster_tears_down_once_per_provider_after_all_runs(
        self, tmp_path: Path
    ) -> None:
        assert self._run(tmp_path, ["kind", "k3d", "kind"], "--shared-cluster") == ["kind", "k3d"]
        runs = [ln for ln in _read_invocation_log(tmp_path) if ln.startswith("run-scenario.sh")]
        assert len(runs) == 3

    def test_scenario_without_provider_gets_no_teardown_and_matrix_continues(
        self, tmp_path: Path
    ) -> None:
        assert self._run(tmp_path, [None, "kind"]) == ["kind"]
        runs = [ln for ln in _read_invocation_log(tmp_path) if ln.startswith("run-scenario.sh")]
        assert len(runs) == 2

    def test_keep_cluster_leaves_the_last_cluster_up(self, tmp_path: Path) -> None:
        # the last run stays up and no teardown follows it
        assert self._run(tmp_path, ["kind", "k3d"], "--keep-cluster") == ["kind"]

    def test_backend_flag_is_gone_from_test(self, tmp_path: Path) -> None:
        result = runner.invoke(app, ["test", "--backend", "kind", "--project-dir", str(tmp_path)])
        assert result.exit_code == 2
        assert "No such option" in result.output


# ═══════════════════════════════════════════════════════════════════════════════
# xig: run-meta.yaml carries the providers of the scenarios, made only once they are found
# ═══════════════════════════════════════════════════════════════════════════════


class TestRunMetaProvider:
    """``cluster_provider`` in run-meta.yaml is the scenarios' ``cluster.provider``."""

    @staticmethod
    def _run(tmp_path: Path, providers: list[str], *, verify_exit: int = 0) -> Path:
        scripts = _setup_engine_stubs(tmp_path, verify_exit=verify_exit)
        proj = _setup_stub_project(tmp_path, [])
        for i, provider in enumerate(providers):
            f = _scenario_yaml(proj / "chart-test" / "scenarios", f"{chr(97 + i)}.yaml")
            f.write_text(f.read_text().replace("provider: kind", f"provider: {provider}"))
        reports = tmp_path / "reports"
        runner.invoke(
            app,
            ["test", "--project-dir", str(proj), "--reports-dir", str(reports)],
            env=_build_env(scripts, _setup_llm_mock(tmp_path)),
        )
        return reports

    @staticmethod
    def _meta(reports: Path) -> dict:
        (run_id,) = list_runs(reports)
        return yaml.safe_load((reports / run_id / "run-meta.yaml").read_text())

    def test_mixed_providers_are_a_sorted_list_and_join_in_the_header(self, tmp_path: Path) -> None:
        reports = self._run(tmp_path, ["k3d", "kind"])
        assert self._meta(reports)["cluster_provider"] == ["k3d", "kind"]
        (run_id,) = list_runs(reports)
        assert collect_run(reports, run_id).cluster_provider == "k3d, kind"

    def test_one_provider_is_a_scalar(self, tmp_path: Path) -> None:
        assert self._meta(self._run(tmp_path, ["k3d"]))["cluster_provider"] == "k3d"

    def test_failed_verify_leaves_no_run_dir(self, tmp_path: Path) -> None:
        reports = self._run(tmp_path, ["kind"], verify_exit=1)
        assert not list(reports.glob("run-*"))


# ═══════════════════════════════════════════════════════════════════════════════
# Fix sub-loop routes through staging (bead u1u.5)
# ═══════════════════════════════════════════════════════════════════════════════


class TestFixLoopStaging:
    """The test loop stages fix writes and skips the re-run when the apply is rejected."""

    def _run(self, tmp_path: Path, llm_output: str) -> tuple[Path, Path, list[str]]:
        scripts = _setup_engine_stubs(tmp_path, result_status="AUTO")
        _write_stub(
            scripts,
            "dispatch-swarm.sh",
            f'#!/usr/bin/env bash\necho "dispatch-swarm.sh" >> {tmp_path}/invocation.log\nexit 1\n',
        )
        proj = _setup_stub_project(tmp_path, ["scenario-staged.yaml"])
        reports = tmp_path / "reports"
        (tmp_path / "llm-out.txt").write_text(llm_output)
        llm = _write_stub(
            tmp_path,
            "llm-staged",
            f"#!/usr/bin/env bash\ncat >/dev/null\ncat {tmp_path}/llm-out.txt\n",
        )
        runner.invoke(
            app,
            [
                "test",
                "--project-dir",
                str(proj),
                "--max-fix-attempts",
                "2",
                "--reports-dir",
                str(reports),
            ],
            env=_build_env(scripts, llm),
        )
        dispatches = [x for x in _read_invocation_log(tmp_path) if x.startswith("dispatch")]
        return proj, reports, dispatches

    def test_rejected_edit_skips_the_rerun_and_is_recorded(self, tmp_path: Path) -> None:
        proj, reports, dispatches = self._run(
            tmp_path,
            "CHANGED FILE: templates/ok.yaml\nkey: v\nCHANGED FILE: evil.sh\necho pwned",
        )
        assert len(dispatches) == 1  # the first run only: both fix attempts were rejected
        assert not (proj / "chart" / "templates" / "ok.yaml").exists()
        hist = json.loads((reports / "fixes" / "rec-scenario-staged" / "history.json").read_text())
        assert [e["re_run_status"] for e in hist] == ["NOT_RUN", "NOT_RUN"]
        assert "script-like" in hist[0]["violations"][0]

    def test_applied_edit_is_staged_then_promoted_and_rerun(self, tmp_path: Path) -> None:
        proj, reports, dispatches = self._run(tmp_path, "CHANGED FILE: templates/ok.yaml\nkey: v\n")
        assert len(dispatches) == 3  # first run + one re-run per fix attempt
        assert (proj / "chart" / "templates" / "ok.yaml").read_text() == "key: v\n"
        stage = reports / "fixes" / "rec-scenario-staged" / "fix-stage"
        assert (stage / "attempt-1" / "chart" / "templates" / "ok.yaml").is_file()
        assert (stage / "attempt-2" / "fix.diff").is_file()
