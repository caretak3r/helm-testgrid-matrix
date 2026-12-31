"""``new`` scaffold must fail closed and derive what it can from the project."""

from __future__ import annotations

import subprocess
from pathlib import Path

import yaml
from typer.testing import CliRunner

from helm_testgrid_matrix.main import app

runner = CliRunner()


def _scenario(project: Path, category: str, name: str) -> dict[str, object]:
    path = project / "chart-test" / "scenarios" / category / f"{category}-{name}.yaml"
    doc = yaml.safe_load(path.read_text())
    assert isinstance(doc, dict)
    return doc


def _new(project: Path, target: str) -> tuple[int, str]:
    result = runner.invoke(app, ["new", target, "--project-dir", str(project)])
    return result.exit_code, result.output


def test_unedited_smoke_stub_fails(tmp_path: Path) -> None:
    code, _ = _new(tmp_path, "certificates/cert-manager")
    assert code == 0
    smoke = tmp_path / "chart-test" / "assertions" / "cert-manager-smoke.sh"
    proc = subprocess.run(["bash", str(smoke)], capture_output=True, text=True, timeout=15)
    assert proc.returncode == 1
    assert (
        "FAIL: cert-manager-smoke.sh is a scaffold stub. "
        "Write the probe before you run this scenario."
    ) in proc.stderr


def test_preinstall_coordinates_come_from_engine_versions(tmp_path: Path) -> None:
    code, _ = _new(tmp_path, "ingress-controllers/traefik")
    assert code == 0
    pre = _scenario(tmp_path, "ingress-controllers", "traefik")["cluster"]["preinstall"][0]  # type: ignore[index]
    assert pre["chart"] == "traefik"
    assert pre["version"] == "34.0.0"
    assert pre["repo"]["url"] == "https://traefik.github.io/charts"


def test_oci_pin_scaffolds_a_registry_chart_reference_without_repo(tmp_path: Path) -> None:
    code, _ = _new(tmp_path, "gateway-api/envoy-gateway")
    assert code == 0
    pre = _scenario(tmp_path, "gateway-api", "envoy-gateway")["cluster"]["preinstall"][0]  # type: ignore[index]
    assert pre["chart"] == "oci://docker.io/envoyproxy/gateway-helm"
    assert pre["version"] == "1.3.0"
    assert "repo" not in pre


def test_placeholders_are_listed(tmp_path: Path) -> None:
    # nginx-ingress has no versions.yaml entry, so its coordinates stay TODO.
    code, out = _new(tmp_path, "ingress-controllers/nginx-ingress")
    assert code == 0
    assert "Edit before you run:" in out
    scenario = "chart-test/scenarios/ingress-controllers/ingress-controllers-nginx-ingress.yaml"
    assert f"{scenario}:" in out
    assert "chart: TODO/nginx-ingress" in out
    assert "chart-test/assertions/nginx-ingress-smoke.sh:" in out


def test_wrong_category_suggests_right_one(tmp_path: Path) -> None:
    code, out = _new(tmp_path, "networking/traefik")
    assert code == 1
    assert "Did you mean 'ingress-controllers/traefik'?" in out


def test_release_and_chart_derived_from_project(tmp_path: Path) -> None:
    (tmp_path / "helm-testgrid-matrix.yaml").write_text("project: { name: acme-app }\n")
    (tmp_path / "Chart.yaml").write_text("name: acme-app\nversion: 0.1.0\n")
    code, _ = _new(tmp_path, "certificates/cert-manager")
    assert code == 0
    product = _scenario(tmp_path, "certificates", "cert-manager")["product"]
    assert product["chart"] == "."  # type: ignore[index]
    assert product["release"] == "acme-app"  # type: ignore[index]
