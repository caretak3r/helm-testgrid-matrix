"""Offline coverage for project configuration, separate from scenario schema versions."""

from pathlib import Path

import pytest
import yaml
from typer.testing import CliRunner

from helm_testgrid_matrix.commands.run_cmd import (
    _find_all_scenarios,
    _find_scenarios_by_integration,
)
from helm_testgrid_matrix.main import app

runner = CliRunner()


def test_init_remembers_custom_chart_for_new_and_repeat_init(tmp_path: Path) -> None:
    chart = tmp_path / "deploy" / "my #chart"
    chart.mkdir(parents=True)
    (chart / "Chart.yaml").write_text("name: widget\n")
    args = ["--project-dir", str(tmp_path)]
    result = runner.invoke(app, ["init", *args, "--chart", str(chart)])
    assert result.exit_code == 0, result.output
    config = tmp_path / "helm-testgrid-matrix.yaml"
    before = config.read_bytes()
    assert yaml.safe_load(before)["chart_dir"] == "deploy/my #chart"
    assert runner.invoke(app, ["init", *args]).exit_code == 0
    assert config.read_bytes() == before
    result = runner.invoke(app, ["new", "capability/labels", *args])
    assert result.exit_code == 0, result.output
    scenarios = tmp_path / "chart-test/scenarios"
    for path in (scenarios / "minimal.yaml", scenarios / "capability/capability-labels.yaml"):
        product = yaml.safe_load(path.read_text())["product"]
        assert product["chart"] == "deploy/my #chart"
        assert product["namespace"] == "widget"


def test_extra_sources_are_shared_by_run_test_list_and_pick(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("CTS_SCENARIOS_DIR", raising=False)
    (tmp_path / "helm-testgrid-matrix.yaml").write_text(
        """schema_version: 2
scenarios_dir: primary
scenario_sources: [primary/sub, vendor/other repo]
registries: [registry.example:5000]
pull_secrets: [private-images]
dependencies: [redis]
"""
    )
    first = tmp_path / "primary/sub/first.yaml"
    second = tmp_path / "vendor/other repo/nested/policy-example-basic.yml"
    for i, path in enumerate([first, second]):
        path.parent.mkdir(parents=True)
        path.write_text(
            f"id: test-{i}\ncluster: {{provider: kind}}\n"
            "product: {chart: chart, release: app, namespace: app}\n"
            "asserts: [{type: pods-ready, namespace: app}]\n"
        )
    assert _find_all_scenarios(tmp_path) == [first, second]
    assert _find_scenarios_by_integration(tmp_path, "EXAMPLE") == [second]
    args = ["--project-dir", str(tmp_path)]
    listed = runner.invoke(app, ["list", "variants", *args])
    assert listed.exit_code == 0, listed.output
    assert listed.stdout.splitlines() == [str(first), str(second)]
    pick = ["generate", "pick", "--category", "policy", "--integration", "example"]
    picked = runner.invoke(app, [*pick, "--variant", "basic", *args])
    assert picked.exit_code == 0, picked.output
    assert yaml.safe_load(picked.stdout)["id"] == "test-1"
    override = runner.invoke(app, ["list", "variants", *args, "--scenarios-dir", str(first.parent)])
    assert override.stdout.splitlines() == [str(first)]


@pytest.mark.parametrize(
    "field",
    [
        "registries: [{password: hidden}]",
        "registries: ['https://user:hidden@example.com']",
        "pull_secrets: [{token: hidden}]",
        "dependencies: redis",
        "chart_dir: ../other",
        "values_map: /tmp/outside",
        "scenario_sources: ./tests",
        "scenario_sources: [https://example.com/remote]",
        "scenario_sources: [outside]",
    ],
)
def test_invalid_v2_fails_before_discovery(
    tmp_path: Path, field: str, capsys: pytest.CaptureFixture[str]
) -> None:
    (tmp_path / "helm-testgrid-matrix.yaml").write_text(f"schema_version: 2\n{field}\n")
    (tmp_path / "outside").symlink_to(tmp_path.parent)
    scenarios = tmp_path / "chart-test/scenarios"
    scenarios.mkdir(parents=True)
    (scenarios / "local.yaml").write_text("id: local\n")
    with pytest.raises(SystemExit):
        _find_all_scenarios(tmp_path)
    diagnostic = capsys.readouterr().err
    assert field.split(":")[0] in diagnostic
    assert "hidden" not in diagnostic


def test_fix_uses_configured_chart_and_resolves_ids_from_extra_sources(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    from helm_testgrid_matrix.commands.fix_cmd import FixContext, fix_cmd

    monkeypatch.delenv("CTS_SCENARIOS_DIR", raising=False)
    (tmp_path / "helm-testgrid-matrix.yaml").write_text(
        "schema_version: 2\nchart_dir: deploy/chart\nscenario_sources: [vendor/cases]\n"
    )
    (tmp_path / "chart-test/scenarios").mkdir(parents=True)
    extra = tmp_path / "vendor/cases"
    extra.mkdir(parents=True)
    (extra / "widget.yml").write_text("id: widget\n")
    reports = tmp_path / "reports"
    prompt_dir = reports / "fixes/rec"
    prompt_dir.mkdir(parents=True)
    (prompt_dir / ".fix-prompt.json").write_text('{"scenario_path":"widget"}')
    assert FixContext("rec", reports, tmp_path, {}).chart_dir == tmp_path / "deploy/chart"
    explicit = FixContext("rec", reports, tmp_path, {"chart_path": "different"})
    assert explicit.chart_dir == tmp_path / "different"
    # An empty prompt stops after ID lookup and before any model or cluster access.
    with pytest.raises(SystemExit) as error:
        fix_cmd(rec_id="rec", project_dir=str(tmp_path), reports_dir=str(reports))
    assert error.value.code == 21


@pytest.mark.parametrize("header", ["schema_version: 1", "# unversioned"])
def test_legacy_projects_ignore_v2_fields(tmp_path: Path, header: str) -> None:
    (tmp_path / "helm-testgrid-matrix.yaml").write_text(
        f"{header}\nscenarios_dir: primary\nscenario_sources: [missing]\nchart_dir: missing\n"
    )
    primary = tmp_path / "primary"
    primary.mkdir()
    scenario = primary / "one.yaml"
    scenario.write_text("id: one\n")
    assert _find_all_scenarios(tmp_path) == [scenario]
    (tmp_path / "Chart.yaml").write_text("name: widget\n")
    result = runner.invoke(app, ["init", "--project-dir", str(tmp_path)])
    assert result.exit_code == 0, result.output
    assert (tmp_path / "chart-test/scenarios/minimal.yaml").is_file()
    assert not (primary / "minimal.yaml").exists()


def test_scaffolding_writes_only_to_the_configured_primary_directory(tmp_path: Path) -> None:
    config = tmp_path / "helm-testgrid-matrix.yaml"
    config.write_text(
        "schema_version: 2\nchart_dir: .\nscenarios_dir: primary\nscenario_sources: [vendor]\n"
    )
    (tmp_path / "Chart.yaml").write_text("name: widget\n")
    (tmp_path / "vendor").mkdir()
    for args in (["init"], ["new", "capability/labels"]):
        result = runner.invoke(app, [*args, "--project-dir", str(tmp_path)])
        assert result.exit_code == 0, result.output
    assert (tmp_path / "primary/minimal.yaml").is_file()
    assert (tmp_path / "primary/capability/capability-labels.yaml").is_file()
    assert not (tmp_path / "chart-test/scenarios").exists()
    assert not list((tmp_path / "vendor").iterdir())
