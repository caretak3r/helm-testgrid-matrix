"""Tests for optional per-assert `name` field in collect.py and render.py."""

import tempfile
from pathlib import Path

from testgrid.collect import Assertion, _scenario_from_result
from testgrid.render import _build_error_block


def test_collect_parses_name_from_result_yaml():
    """collect.py reads name from result.yaml asserts."""
    doc = {
        "scenario_id": "test-scenario",
        "status": "PASS",
        "asserts": [
            {
                "type": "smoke-script",
                "name": "alpha",
                "status": "PASS",
                "notes": "alpha notes",
            },
            {
                "type": "smoke-script",
                "status": "PASS",
                "notes": "unnamed notes",
            },
        ],
    }

    scenario = _scenario_from_result(doc, agent=None)

    assert len(scenario.asserts) == 2

    # First assert has name
    assert scenario.asserts[0].type == "smoke-script"
    assert scenario.asserts[0].name == "alpha"
    assert scenario.asserts[0].status == "PASS"

    # Second assert has no name (empty string)
    assert scenario.asserts[1].type == "smoke-script"
    assert scenario.asserts[1].name == ""
    assert scenario.asserts[1].status == "PASS"


def test_collect_coerces_name_to_string():
    """collect.py safely coerces name to string."""
    doc = {
        "scenario_id": "test-scenario",
        "status": "PASS",
        "asserts": [
            {
                "type": "smoke-script",
                "name": None,  # null in YAML
                "status": "PASS",
            },
        ],
    }

    scenario = _scenario_from_result(doc, agent=None)

    assert scenario.asserts[0].name == ""


def test_render_error_uses_name_when_set():
    """render.py uses assert name in error messages when set."""
    from testgrid.collect import Scenario

    with tempfile.TemporaryDirectory() as tmpdir:
        scenario = Scenario(
            id="test-scenario",
            status="FAIL",
            asserts=[
                Assertion(
                    type="smoke-script",
                    name="check_api",
                    status="FAIL",
                    notes="API check failed",
                ),
            ],
        )

        error_block = _build_error_block(scenario, Path(tmpdir))

        assert error_block.error_content is not None
        assert "check_api:" in error_block.error_content.content
        assert "API check failed" in error_block.error_content.content


def test_render_error_uses_type_when_name_empty():
    """render.py uses assert type in error messages when name is empty."""
    from testgrid.collect import Scenario

    with tempfile.TemporaryDirectory() as tmpdir:
        scenario = Scenario(
            id="test-scenario",
            status="FAIL",
            asserts=[
                Assertion(
                    type="smoke-script",
                    name="",
                    status="FAIL",
                    notes="Unnamed failed",
                ),
            ],
        )

        error_block = _build_error_block(scenario, Path(tmpdir))

        assert error_block.error_content is not None
        assert "smoke-script:" in error_block.error_content.content
        assert "Unnamed failed" in error_block.error_content.content


def test_render_mixed_named_and_unnamed_asserts():
    """render.py handles mix of named and unnamed asserts in error."""
    from testgrid.collect import Scenario

    with tempfile.TemporaryDirectory() as tmpdir:
        scenario = Scenario(
            id="test-scenario",
            status="FAIL",
            asserts=[
                Assertion(
                    type="smoke-script",
                    name="check_api",
                    status="FAIL",
                    notes="API failed",
                ),
                Assertion(
                    type="pods-ready",
                    name="",
                    status="FAIL",
                    notes="Pods not ready",
                ),
            ],
        )

        error_block = _build_error_block(scenario, Path(tmpdir))

        assert error_block.error_content is not None
        assert "check_api:" in error_block.error_content.content
        assert "API failed" in error_block.error_content.content
        assert "pods-ready:" in error_block.error_content.content
        assert "Pods not ready" in error_block.error_content.content
