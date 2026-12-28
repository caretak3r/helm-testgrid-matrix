"""The testgrid CLI never assumes the bundled sample chart: the caller names the scenarios."""

from pathlib import Path

import pytest
import yaml

from testgrid.cli import main


def _scenarios(root: Path) -> Path:
    scenarios = root / "scenarios"
    (scenarios / "network").mkdir(parents=True)
    (scenarios / "network/demo.yaml").write_text(
        "id: demo\ncluster:\n  provider: kind\nproduct:\n  chart: ./chart\n"
        "  release: r\n  namespace: n\nasserts: []\ntags: []\n"
    )
    return scenarios


def test_build_without_scenarios_renders_no_catalog(tmp_path: Path) -> None:
    reports = tmp_path / "reports"
    reports.mkdir()
    out = tmp_path / "dist"
    assert main(["build", "--reports", str(reports), "--out", str(out)]) == 0
    html = (out / "support-matrix.html").read_text()
    assert "scenario directory" in html and "% passing" not in html
    assert "capability" not in html
    assert not (out / "catalog").exists()


def test_build_with_explicit_scenarios_renders_catalog(tmp_path: Path) -> None:
    reports = tmp_path / "reports"
    reports.mkdir()
    out = tmp_path / "dist"
    scenarios = _scenarios(tmp_path)
    assert (
        main(["build", "--reports", str(reports), "--scenarios", str(scenarios), "--out", str(out)])
        == 0
    )
    assert "demo" in (out / "support-matrix.html").read_text()


def test_catalog_requires_scenarios(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    with pytest.raises(SystemExit) as exc:
        main(["catalog"])
    assert exc.value.code == 2
    assert "--scenarios" in capsys.readouterr().err


def test_catalog_with_explicit_scenarios(tmp_path: Path) -> None:
    out = tmp_path / "catalog.yaml"
    assert main(["catalog", "--scenarios", str(_scenarios(tmp_path)), "--out", str(out)]) == 0
    assert "network" in yaml.safe_load(out.read_text())
