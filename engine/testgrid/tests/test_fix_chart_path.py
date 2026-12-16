"""The fix flow must target the failing scenario's real chart directory."""

from __future__ import annotations

import json
from dataclasses import asdict
from pathlib import Path

import pytest

from testgrid.collect import Run, Scenario
from testgrid.recommendations import (
    generate_recommendations,
    load_recommendations,
    save_recommendations,
)
from testgrid.render import _write_fix_prompt_files

SID = "labels-on"


def _scenarios(tmp_path: Path, chart_line: str) -> Path:
    d = tmp_path / "chart-test" / "scenarios"
    d.mkdir(parents=True)
    (d / f"{SID}.yaml").write_text(f"product:\n{chart_line}  release: r\n  namespace: n\n")
    return d


def _runs() -> list[Run]:
    return [
        Run(
            run_id="run-1",
            timestamp_utc="2026-01-01T00:00:00Z",
            scenarios=[Scenario(id=SID, name=SID, status="FAIL", fail_stage="assert")],
        )
    ]


def test_chart_path_comes_from_scenario_and_reaches_fix_prompt_json(tmp_path: Path) -> None:
    """Old code defaulted to the framework's own sample chart path and
    hard-coded "chart" in .fix-prompt.json."""
    sdir = _scenarios(tmp_path, "  chart: mychart\n")
    (rec,) = generate_recommendations(_runs(), scenarios_dir=sdir)
    assert rec.chart_path == "mychart"
    assert "**Chart path:** `mychart`" in rec.fix_prompt
    assert "sample-product-chart" not in rec.fix_prompt

    _write_fix_prompt_files(tmp_path, [asdict(rec)])
    data = json.loads((tmp_path / "fixes" / rec.id / ".fix-prompt.json").read_text())
    assert data["chart_path"] == "mychart"


def test_old_recommendations_json_without_chart_path_loads(tmp_path: Path) -> None:
    """A recommendations.json written before the field existed must load with chart_path "chart"."""
    (rec,) = generate_recommendations(_runs())
    save_recommendations(tmp_path, [rec])
    path = tmp_path / "recommendations.json"
    data = json.loads(path.read_text())
    for r in data["recommendations"]:
        r.pop("chart_path", None)
    path.write_text(json.dumps(data))
    (loaded,) = load_recommendations(tmp_path)
    assert loaded.chart_path == "chart"


@pytest.mark.parametrize(
    "value",
    [
        "/etc/passwd",
        "../outside",
        "a/../../outside",
        "oci://registry.example.com/charts/app",
        "https://example.com/app.tgz",
    ],
)
def test_unsafe_chart_values_fall_back_to_chart(tmp_path: Path, value: str) -> None:
    """Absolute, escaping or URL/OCI product.chart values would be rejected by
    FixContext (or be non-directories); they must become "chart"."""
    sdir = _scenarios(tmp_path, f"  chart: {value}\n")
    (rec,) = generate_recommendations(_runs(), scenarios_dir=sdir)
    assert rec.chart_path == "chart"


def test_default_without_product_chart_is_chart(tmp_path: Path) -> None:
    """No product.chart (or no scenarios dir) must yield "chart", not the sample chart path."""
    sdir = _scenarios(tmp_path, "")
    assert generate_recommendations(_runs(), scenarios_dir=sdir)[0].chart_path == "chart"
    assert generate_recommendations(_runs())[0].chart_path == "chart"
