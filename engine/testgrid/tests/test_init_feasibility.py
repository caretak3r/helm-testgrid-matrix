"""``init`` ends with one POSSIBLE or IMPOSSIBLE line per registered pack."""

from __future__ import annotations

import re
import shutil
from pathlib import Path

import yaml
from typer.testing import CliRunner

from helm_testgrid_matrix.commands.init_cmd import DRAFT_MARKER
from helm_testgrid_matrix.main import app

runner = CliRunner()

SAMPLE = Path(__file__).resolve().parents[3] / "examples/sample-product-chart"
LINE = re.compile(r"^(POSSIBLE|IMPOSSIBLE) (capabilities|configurations)/[\w./-]+( - .+)?$")
CERT_MANAGER = "capabilities/certificates/cert-manager"
RBAC_CREATE = "configurations/rbac/create"

DEPLOYMENT = """\
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Release.Name }}
spec:
  selector: {matchLabels: {app: x}}
  template:
    metadata: {labels: {app: x}}
    spec:
      containers: [{name: x, image: x}]
"""


def _verdicts(output: str) -> dict[str, str]:
    lines = [line for line in output.splitlines() if line.startswith(("POSSIBLE", "IMPOSSIBLE"))]
    assert all(LINE.match(line) for line in lines), lines
    return {line.split()[1]: line for line in lines}


def _sample_project(project: Path, *, reviewed_map: bool) -> None:
    shutil.copytree(SAMPLE / "chart", project / "chart")
    if reviewed_map:
        (project / "chart-test").mkdir()
        shutil.copy(SAMPLE / "chart-test/values-map.yaml", project / "chart-test/values-map.yaml")


def _init(project: Path) -> str:
    result = runner.invoke(
        app, ["init", "--project-dir", str(project)], env={"CTS_NON_INTERACTIVE": "1"}
    )
    assert result.exit_code == 0, result.output
    return result.output


def test_chart_without_rbac_surface_is_impossible_for_the_rbac_pack(tmp_path: Path) -> None:
    chart = tmp_path / "chart"
    (chart / "templates").mkdir(parents=True)
    (chart / "Chart.yaml").write_text("apiVersion: v2\nname: bare\nversion: 0.1.0\n")
    (chart / "templates/deployment.yaml").write_text(DEPLOYMENT)
    verdicts = _verdicts(_init(tmp_path))
    assert verdicts[CERT_MANAGER] == f"POSSIBLE {CERT_MANAGER}"
    assert verdicts[RBAC_CREATE].startswith(f"IMPOSSIBLE {RBAC_CREATE} - rbac.create: no Role/")


def test_sample_chart_with_its_reviewed_map_is_possible_for_the_live_packs(tmp_path: Path) -> None:
    _sample_project(tmp_path, reviewed_map=True)
    verdicts = _verdicts(_init(tmp_path))
    assert verdicts[CERT_MANAGER] == f"POSSIBLE {CERT_MANAGER}"
    assert verdicts[RBAC_CREATE] == f"POSSIBLE {RBAC_CREATE}"


def test_fresh_draft_of_the_sample_chart_is_possible_for_the_live_packs(tmp_path: Path) -> None:
    # `and .Values.serviceAccount.create .Values.rbac.create` gates the Role.
    _sample_project(tmp_path, reviewed_map=False)
    verdicts = _verdicts(_init(tmp_path))
    assert verdicts[CERT_MANAGER] == f"POSSIBLE {CERT_MANAGER}"
    assert verdicts[RBAC_CREATE] == f"POSSIBLE {RBAC_CREATE}"


def test_fresh_draft_keeps_every_intent_of_the_reviewed_map(tmp_path: Path) -> None:
    _sample_project(tmp_path, reviewed_map=False)
    _init(tmp_path)
    drafted = yaml.safe_load((tmp_path / "chart-test/values-map.yaml").read_text())["intents"]
    reviewed = yaml.safe_load((SAMPLE / "chart-test/values-map.yaml").read_text())["intents"]
    assert {name: drafted.get(name) for name in reviewed} == reviewed


MAP = "chart-test/values-map.yaml"
FRESH = f"Source: draft values map (drafted this run, not reviewed) {MAP}"
EARLIER = f"Source: draft values map (written by an earlier init run, not reviewed) {MAP}"
REVIEWED = f"Source: reviewed values map {MAP}"


def test_report_names_the_map_that_it_reads(tmp_path: Path) -> None:
    _sample_project(tmp_path, reviewed_map=False)
    first = _init(tmp_path).splitlines()
    assert first[first.index(FRESH) - 1] == "Pack feasibility for this chart:"
    assert (tmp_path / MAP).read_text().startswith(DRAFT_MARKER + "\n")
    second = _init(tmp_path).splitlines()
    assert EARLIER in second
    assert FRESH not in second
    assert REVIEWED not in second


def test_removing_the_draft_marker_makes_the_map_reviewed(tmp_path: Path) -> None:
    _sample_project(tmp_path, reviewed_map=False)
    _init(tmp_path)
    path = tmp_path / MAP
    path.write_text(path.read_text().removeprefix(DRAFT_MARKER + "\n"))
    third = _init(tmp_path).splitlines()
    assert REVIEWED in third
    assert EARLIER not in third


def test_marked_draft_still_parses_as_the_map(tmp_path: Path) -> None:
    _sample_project(tmp_path, reviewed_map=False)
    _init(tmp_path)
    assert yaml.safe_load((tmp_path / MAP).read_text())["schema_version"] == 1


def test_hand_written_map_is_reviewed(tmp_path: Path) -> None:
    _sample_project(tmp_path, reviewed_map=True)
    assert REVIEWED in _init(tmp_path).splitlines()


def test_report_is_repeated_on_an_initialized_project_and_covers_project_packs(
    tmp_path: Path,
) -> None:
    _sample_project(tmp_path, reviewed_map=True)
    pack = tmp_path / "chart-test/packs/configurations/pdb/enable"
    pack.mkdir(parents=True)
    (pack / "pack.yaml").write_text(
        "preinstall: []\nintents:\n  pdb.enable: true\nmin_depth: L2\n"
        "asserts:\n  - type: pods-ready\n    namespace: $product\n"
    )
    _init(tmp_path)
    second = _init(tmp_path)
    assert "already initialized" in second
    verdicts = _verdicts(second)
    assert verdicts["configurations/pdb/enable"].endswith(
        " - pdb.enable: chart has no PodDisruptionBudget template"
    )
    assert verdicts[RBAC_CREATE] == f"POSSIBLE {RBAC_CREATE}"
