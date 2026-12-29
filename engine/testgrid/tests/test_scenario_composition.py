"""WS1 thin manifests and compatibility with the existing v1 scenario library."""

from copy import deepcopy
from pathlib import Path

import pytest
import yaml

from helm_testgrid_matrix.commands import pack_spec

PRODUCT = {"chart": "./chart", "release": "app", "namespace": "shop"}
READY = {"type": "pods-ready", "namespace": "shop"}


def test_v1_library_validates_without_pack_resolution() -> None:
    # The bundled engine in this checkout shares the canonical sample project.
    project = next(
        root / "examples/sample-product-chart"
        for root in Path(__file__).resolve().parents
        if (root / "examples/sample-product-chart/chart-test/scenarios").is_dir()
    )
    counts = {"integration": 0, "capability": 0}
    for path in (project / "chart-test/scenarios").rglob("*.y*ml"):
        doc = pack_spec._read(path)
        if any(doc.get(axis) for axis in ("capabilities", "configurations")):
            continue
        before = deepcopy(doc)
        assert pack_spec.compose_scenario(project, doc) == (before, []), path
        for alias in counts:
            counts[alias] += alias in doc
    assert all(counts.values()), counts


@pytest.mark.parametrize("axis", ["capabilities", "configurations"])
def test_empty_axis_keeps_v1_requirements(tmp_path: Path, axis: str) -> None:
    doc = {"id": "v1", "product": PRODUCT, "asserts": [], axis: []}
    with pytest.raises(ValueError, match="invalid scenario"):
        pack_spec.compose_scenario(tmp_path, doc)


def test_expansion_is_ordered_repeatable_and_does_not_change_the_source(tmp_path: Path) -> None:
    doc = {
        "id": "shop",
        "product": {**PRODUCT, "intents": {"rbac.create": True, "replicas": 0}},
        "configurations": [{"ref": "rbac/create"}],
        "capabilities": [{"ref": "certificates/cert-manager"}],
        "asserts": [READY],
        "tags": ["matrix"],
    }
    before = deepcopy(doc)
    expanded, sources = pack_spec.compose_scenario(tmp_path, doc)
    assert doc == before
    assert sources == ["configurations/rbac/create"] * 2 + [
        "capabilities/certificates/cert-manager"
    ]
    assert expanded["asserts"] == [
        {"type": "rbac-objects", "namespace": "shop", "expect_present": True},
        READY,
        {
            "type": "pods-ready",
            "namespace": "cert-manager",
            "selector": "app.kubernetes.io/instance=cert-manager",
        },
        READY,
    ]
    assert expanded["cluster"]["provider"] == "kind"
    assert expanded["cluster"]["preinstall"][0]["release"] == "cert-manager"
    assert expanded["product"] == doc["product"] and expanded["tags"] == ["matrix"]
    assert "capabilities" not in expanded and "configurations" not in expanded
    assert pack_spec.compose_scenario(tmp_path, expanded) == (expanded, [])


@pytest.mark.parametrize("value", [False, 1, "true"])
@pytest.mark.parametrize("source", ["pack", "product"])
def test_conflicting_typed_intents_name_both_sources(
    tmp_path: Path, value: object, source: str
) -> None:
    requests = {"rbac.create": value}
    doc = {
        "id": "shop",
        "product": {**PRODUCT, "intents": requests if source == "product" else {}},
        "configurations": [{"ref": "rbac/create"}],
        "asserts": [],
    }
    if source == "pack":
        directory = tmp_path / "chart-test/packs/capabilities/test/other"
        directory.mkdir(parents=True)
        (directory / "pack.yaml").write_text(
            yaml.safe_dump(
                {
                    "preinstall": [],
                    "intents": requests,
                    "min_depth": "L2",
                    "asserts": [READY],
                }
            )
        )
        doc["capabilities"] = [{"ref": "test/other"}]
    with pytest.raises(ValueError, match="intent conflict.*rbac.create") as exc:
        pack_spec.compose_scenario(tmp_path, doc)
    assert "rbac/create" in str(exc.value)
    assert ("test/other" if source == "pack" else "product.intents") in str(exc.value)


def test_pack_policy_paths_resolve_from_consumer_root(tmp_path: Path) -> None:
    root = tmp_path / "chart-test/packs/capabilities/test/policy"
    (root / "fixtures").mkdir(parents=True)
    for name in ["bad", "good"]:
        (root / "fixtures" / name).write_text(name)
    (root / "pack.yaml").write_text("""\
preinstall: []
intents: {}
min_depth: L3
asserts:
  - type: policy-denies-violation
    namespace: $product
    policy_type: vap
    policy_name: test
    violating_fixture: fixtures/bad
    compliant_fixture: fixtures/good
""")
    doc = {
        "id": "policy",
        "cluster": {"provider": "k3d", "k8s_version": "v1.33.0"},
        "product": PRODUCT,
        "capabilities": [{"ref": "test/policy"}],
        "asserts": [],
    }
    expanded, _ = pack_spec.compose_scenario(tmp_path, doc)
    assert expanded["cluster"] == {**doc["cluster"], "preinstall": []}
    (check,) = expanded["asserts"]
    for field, name in [("violating_fixture", "bad"), ("compliant_fixture", "good")]:
        assert (tmp_path / check[field]).read_text() == name
        assert not Path(check[field]).is_absolute()


def test_assertion_paths_resolve_from_the_runner_base(tmp_path: Path) -> None:
    pack = tmp_path / "chart-test/packs/capabilities/test/smoke"
    (pack / "fixtures").mkdir(parents=True)
    script = pack / "fixtures/check.sh"
    script.write_text("#!/bin/sh\n")
    script.chmod(0o755)
    (pack / "pack.yaml").write_text("""\
preinstall: []
intents: {}
min_depth: L2
asserts:
  - {type: pods-ready, namespace: $product}
  - {type: smoke-script, path: fixtures/check.sh}
""")
    doc = {
        "id": "smoke",
        "cluster": {"provider": "kind"},
        "product": PRODUCT,
        "capabilities": [{"ref": "test/smoke"}],
        "asserts": [],
    }
    runner_base = tmp_path / "chart-test"  # unconfigured nested layout
    for base, expected in [
        (None, "chart-test/packs/capabilities/test/smoke/fixtures/check.sh"),
        (tmp_path, "chart-test/packs/capabilities/test/smoke/fixtures/check.sh"),
        (runner_base, "packs/capabilities/test/smoke/fixtures/check.sh"),
    ]:
        expanded, _ = pack_spec.compose_scenario(tmp_path, doc, base)
        path = expanded["asserts"][1]["path"]
        assert path == expected
        assert (base or tmp_path).joinpath(path).resolve() == script.resolve()
