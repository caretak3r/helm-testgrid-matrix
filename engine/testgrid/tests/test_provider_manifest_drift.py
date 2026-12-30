"""The provider manifest, schema enum, CLI backends and collector must agree."""

from __future__ import annotations

import json
from pathlib import Path

import yaml

from helm_testgrid_matrix.flags import SUPPORTED_BACKENDS
from testgrid.collect import CLOUD_PROVIDERS

ENGINE_DIR = Path(__file__).resolve().parents[2]
MANIFEST = yaml.safe_load((ENGINE_DIR / "defaults" / "providers.yaml").read_text())["providers"]
SCHEMA = json.loads((ENGINE_DIR / "templates" / "scenario.schema.json").read_text())


def test_schema_enum_manifest_and_cli_backends_agree() -> None:
    enum = SCHEMA["properties"]["cluster"]["properties"]["provider"]["enum"]
    assert set(enum) == set(MANIFEST) == set(SUPPORTED_BACKENDS)


def test_cloud_providers_are_the_authored_only_entries() -> None:
    assert {k for k, v in MANIFEST.items() if v["lifecycle"] == "authored-only"} == CLOUD_PROVIDERS


def test_every_local_provider_has_a_context_prefix() -> None:
    for name, spec in MANIFEST.items():
        if name not in CLOUD_PROVIDERS:
            assert spec["lifecycle"] == "local", name
            assert "context_prefix" in spec, name
