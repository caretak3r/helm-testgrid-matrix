"""Single-pack validation without a chart, a cluster or a network."""

from pathlib import Path

import pytest
import yaml

from helm_testgrid_matrix.commands.pack_spec import load_pack

CAP = "certificates/cert-manager"
CONFIG = "rbac/create"
MANIFEST = """\
preinstall: []
intents: {rbac.create: true, replicas: 2, mode: "false"}
min_depth: L2
asserts:
  - {type: pods-ready, namespace: $product}
"""


@pytest.fixture
def manifest(tmp_path: Path) -> Path:
    path = tmp_path / "chart-test/packs/configurations" / CONFIG / "pack.yaml"
    path.parent.mkdir(parents=True)
    path.write_text(MANIFEST)
    return path


def test_engine_packs_supply_reusable_inputs(tmp_path: Path) -> None:
    cap = load_pack(tmp_path, "capabilities", CAP, product_namespace="shop")
    (addon,) = cap.preinstall
    assert addon["release"] == "cert-manager"
    assert addon["namespace"] == cap.asserts[0]["namespace"] == "cert-manager"
    assert cap.asserts[0]["type"] == "pods-ready"
    assert yaml.safe_load(cap.fixtures[addon["values"]].read_text()) == {"installCRDs": True}

    for ns in ("shop", "other"):
        config = load_pack(tmp_path, "configurations", CONFIG, product_namespace=ns)
        assert config.preinstall == [] and config.fixtures == {}
        assert config.intents == {"rbac.create": True}
        assert config.min_depth == "L2"
        assert config.asserts == [
            {"type": "rbac-objects", "namespace": ns, "expect_present": True},
            {"type": "pods-ready", "namespace": ns},
        ]


def test_consumer_pack_shadows_engine_and_preserves_types(tmp_path: Path, manifest: Path) -> None:
    pack = load_pack(tmp_path, "configurations", CONFIG, product_namespace="shop")
    assert pack.intents == {"rbac.create": True, "replicas": 2, "mode": "false"}
    assert pack.asserts == [{"type": "pods-ready", "namespace": "shop"}]
    assert manifest.read_text() == MANIFEST


def test_intents_match_scenario_scalar_types(tmp_path: Path, manifest: Path) -> None:
    manifest.write_text(MANIFEST.replace("replicas: 2", "state: off, enabled: false, scale: 1e3"))
    pack = load_pack(tmp_path, "configurations", CONFIG, product_namespace="app")
    assert pack.intents == {
        "rbac.create": True,
        "state": "off",
        "enabled": False,
        "scale": 1000,
        "mode": "false",
    }


def test_pack_type_must_be_dispatchable_even_if_registered(tmp_path: Path, manifest: Path) -> None:
    registry = tmp_path / "chart-test/asserts/registry.yaml"
    registry.parent.mkdir()
    registry.write_text("test_one: L3\n")
    manifest.write_text(MANIFEST.replace("pods-ready", "test_one"))
    with pytest.raises(ValueError, match="pack.yaml"):
        load_pack(tmp_path, "configurations", CONFIG, product_namespace="app")


@pytest.mark.parametrize(
    ("axis", "ref"),
    [
        ("capabilities", CONFIG),
        ("configurations", CAP),
        ("../capabilities", CAP),
        ("capabilities", "../cert-manager"),
        ("configurations", CONFIG + "\n"),
        ("configurations", "/rbac/create"),
        ("configurations", "rbac/../create"),
    ],
)
def test_reject_wrong_axis_missing_pack_and_invalid_ref(
    tmp_path: Path, axis: str, ref: str
) -> None:
    with pytest.raises(ValueError, match="pack"):
        load_pack(tmp_path, axis, ref, product_namespace="shop")


@pytest.mark.parametrize(
    ("original", "invalid"),
    [
        ("preinstall: []", ""),
        ("preinstall: []", "preinstall: [{chart: fake}]"),
        ("preinstall: []", "preinstall: [{kind: raw_manifest}]"),
        ("rbac.create: true", "rbac.create: [true]"),
        ("rbac.create: true", "true: false, 1: 2"),
        ("rbac.create: true", "rbac.create: .nan"),
        ("rbac.create: true", "rbac.create: true, rbac.create: false"),
        ("intents:", "set:"),
        ("min_depth: L2", "min_depth: L1"),
        ("min_depth: L2", ""),
        ("min_depth: L2", "min_depth: L3"),
        ("min_depth: L2", "min_depth: L2\nenforcement: true"),
        ("  - {type: pods-ready, namespace: $product}", "  []"),
        ("pods-ready, namespace: $product", "pods-ready"),
        ("pods-ready", "missing-type"),
        ("$product}", "$product}\n  - {type: missing-type}"),
        ("pods-ready", "helm-status-deployed, release: app"),
        ("pods-ready, namespace: $product", "smoke-script, path: fixtures/check.sh"),
        ("preinstall: []", "preinstall: []\nextra: true"),
        ("preinstall: []", "preinstall: []\n---"),
    ],
)
def test_invalid_override_never_falls_back(
    tmp_path: Path, manifest: Path, original: str, invalid: str
) -> None:
    assert original in MANIFEST
    manifest.write_text(MANIFEST.replace(original, invalid))
    with pytest.raises(ValueError, match="pack.yaml"):
        load_pack(tmp_path, "configurations", CONFIG, product_namespace="shop")


def test_consumer_depth_override_and_custom_l3(tmp_path: Path, manifest: Path) -> None:
    registry = tmp_path / "chart-test/asserts/registry.yaml"
    registry.parent.mkdir()
    registry.write_text("# No overrides yet\n")
    assert load_pack(tmp_path, "configurations", CONFIG, product_namespace="app").min_depth == "L2"
    registry.write_text("pods-ready: L1\ntraffic: L3\n")
    with pytest.raises(ValueError, match="L2"):
        load_pack(tmp_path, "configurations", CONFIG, product_namespace="app")
    manifest.write_text(MANIFEST.replace("L2", "L3") + "  - type: traffic\nenforcement: true\n")
    assert load_pack(tmp_path, "configurations", CONFIG, product_namespace="app").min_depth == "L3"
    for depth in ("dynamic", "L4", "L2"):
        registry.write_text(f"traffic: {depth}\n")
        with pytest.raises(ValueError, match="pack.yaml"):
            load_pack(tmp_path, "configurations", CONFIG, product_namespace="app")


def test_dynamic_script_can_supplement_a_registered_check(tmp_path: Path, manifest: Path) -> None:
    manifest.write_text(MANIFEST + "  - {type: smoke-script, path: fixtures/test.sh}\n")
    script = manifest.parent / "fixtures/test.sh"
    script.parent.mkdir()
    script.write_text("#!/bin/sh\nexit 1\n")
    with pytest.raises(ValueError, match="executable"):
        load_pack(tmp_path, "configurations", CONFIG, product_namespace="app")
    script.chmod(0o755)
    pack = load_pack(tmp_path, "configurations", CONFIG, product_namespace="app")
    assert pack.fixtures == {"fixtures/test.sh": script.resolve()}


def test_pack_fixtures_follow_file_fields_only(tmp_path: Path, manifest: Path) -> None:
    manifest.write_text("""\
preinstall:
  - {kind: raw_manifest, path: fixtures/base.yaml, namespace: $product}
  - {chart: repo/policy, release: policy, namespace: policy, values: {enable: true}}
intents: {}
min_depth: L3
enforcement: true
asserts:
  - {type: service-reachable, service: app, port: 80, path: /health}
  - type: policy-denies-violation
    namespace: $product
    policy_name: restrict
    policy_type: kyverno
    violating_fixture: fixtures/bad.yaml
    compliant_fixture: fixtures/ok.yaml
""")
    directory = manifest.parent / "fixtures"
    directory.mkdir()
    expected = {}
    for name in ("base.yaml", "bad.yaml", "ok.yaml"):
        with pytest.raises(ValueError, match=name):
            load_pack(tmp_path, "configurations", CONFIG, product_namespace="app")
        fixture = directory / name
        fixture.write_text("{}")
        expected[f"fixtures/{name}"] = fixture.resolve()
    pack = load_pack(tmp_path, "configurations", CONFIG, product_namespace="app")
    assert pack.fixtures == expected
    assert pack.preinstall[0]["namespace"] == "app"
    assert pack.preinstall[1]["values"] == {"enable": True}
    assert pack.asserts[0]["path"] == "/health"


@pytest.mark.parametrize("path", ["../outside", "fixtures/../pack.yaml", "fixtures/link", "/etc"])
def test_fixture_paths_stay_inside_pack(tmp_path: Path, manifest: Path, path: str) -> None:
    directory = manifest.parent / "fixtures"
    directory.mkdir()
    (directory / "link").symlink_to(manifest)
    addon = f"{{chart: repo/addon, release: addon, namespace: addon, values: {path}}}"
    manifest.write_text(MANIFEST.replace("preinstall: []", f"preinstall: [{addon}]"))
    with pytest.raises(ValueError, match="fixture"):
        load_pack(tmp_path, "configurations", CONFIG, product_namespace="shop")


def test_missing_or_redirected_override_is_not_an_engine_fallback(
    tmp_path: Path, manifest: Path
) -> None:
    moved = manifest.rename(tmp_path / "outside.yaml")
    with pytest.raises(ValueError, match="pack.yaml"):
        load_pack(tmp_path, "configurations", CONFIG, product_namespace="shop")
    manifest.symlink_to(moved)
    with pytest.raises(ValueError, match="pack.yaml"):
        load_pack(tmp_path, "configurations", CONFIG, product_namespace="shop")
