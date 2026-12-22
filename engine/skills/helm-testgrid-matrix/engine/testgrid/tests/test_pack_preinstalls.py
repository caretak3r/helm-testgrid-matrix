"""WS1 preinstall composition before any cluster access."""

from pathlib import Path
from typing import Any

import pytest
import yaml

from helm_testgrid_matrix.commands import pack_spec

ADDON = {"chart": "repo/base", "release": "base", "namespace": "shop"}
PRODUCT = {"chart": "./chart", "release": "app", "namespace": "shop"}


def pack(project: Path, axis: str, name: str, *items: dict[str, Any]) -> dict[str, str]:
    ref = f"test/{name}"
    directory = project / "chart-test/packs" / axis / ref
    (directory / "fixtures").mkdir(parents=True)
    (directory / "fixtures/input.yaml").write_text(name)
    (directory / "pack.yaml").write_text(
        yaml.safe_dump(
            {
                "preinstall": list(items),
                "intents": {},
                "min_depth": "L2",
                "asserts": [{"type": "pods-ready", "namespace": "$product"}],
            }
        )
    )
    return {"ref": ref}


@pytest.mark.parametrize("reverse_axes", [False, True])
def test_merge_preserves_axis_pack_and_item_order(tmp_path: Path, reverse_axes: bool) -> None:
    manifest = {"kind": "raw_manifest", "path": "fixtures/input.yaml", "namespace": "$product"}
    remote = {"kind": "raw_manifest", "path": "https://example.invalid/crd.yaml"}
    inline = dict(ADDON, release="policy", values={"enabled": False})
    other = dict(ADDON, kind="helm", namespace="other", values="fixtures/input.yaml")
    axes = {
        "capabilities": [
            pack(tmp_path, "capabilities", "z", manifest, other),
            pack(tmp_path, "capabilities", "empty"),
            pack(tmp_path, "capabilities", "a", remote, inline),
        ],
        "configurations": [pack(tmp_path, "configurations", "cfg", manifest)],
    }
    if reverse_axes:
        axes = dict(reversed(axes.items()))
    scenario = {
        "id": "combined",
        "cluster": {"provider": "kind", "preinstall": [ADDON]},
        "product": PRODUCT,
        **axes,
        "asserts": [],
    }
    before = yaml.safe_dump(scenario)
    merged = pack_spec.merge_preinstalls(tmp_path, scenario)
    assert yaml.safe_dump(scenario) == before
    assert merged[0] == ADDON
    cfg = merged.pop(1 if reverse_axes else -1)
    assert cfg["namespace"] == merged[1]["namespace"] == "shop"
    assert Path(cfg["path"]).read_text() == "cfg"
    assert Path(merged[1]["path"]).read_text() == Path(merged[2]["values"]).read_text() == "z"
    assert merged[2] == dict(other, values=merged[2]["values"])
    assert merged[3:] == [remote, inline]


@pytest.mark.parametrize("source", ["same-pack", "same-axis", "other-axis", "repeat", "explicit"])
def test_conflict_names_both_sources_after_namespace_binding(tmp_path: Path, source: str) -> None:
    first = dict(ADDON, namespace="$product")
    duplicate = dict(ADDON, kind="helm", chart="other/chart")
    items = [first, duplicate] if source == "same-pack" else [first]
    ref = pack(tmp_path, "capabilities", "first", *items)
    scenario: dict[str, Any] = {
        "id": "conflict",
        "product": PRODUCT,
        "capabilities": [ref],
        "asserts": [],
    }
    if source == "same-axis":
        scenario["capabilities"].append(pack(tmp_path, "capabilities", "second", duplicate))
    elif source == "other-axis":
        scenario["configurations"] = [pack(tmp_path, "configurations", "second", duplicate)]
    elif source == "repeat":
        scenario["capabilities"].append(ref)
    elif source == "explicit":
        scenario["cluster"] = {"provider": "kind", "preinstall": [duplicate]}
    with pytest.raises(ValueError, match="preinstall conflict") as error:
        pack_spec.merge_preinstalls(tmp_path, scenario)
    message = str(error.value)
    assert "shop/base" in message and "test/first" in message
    assert message.count("preinstall[") == 2
    if source in ("same-axis", "other-axis"):
        assert "test/second" in message
    if source == "repeat":
        assert "capabilities[0]" in message and "capabilities[1]" in message
    if source == "explicit":
        assert "cluster.preinstall[0]" in message


def test_pack_cannot_replace_product_release(tmp_path: Path) -> None:
    scenario = {
        "id": "conflict",
        "product": PRODUCT,
        "configurations": [pack(tmp_path, "configurations", "cfg", dict(ADDON, release="app"))],
        "asserts": [],
    }
    with pytest.raises(ValueError, match="shop/app.*product"):
        pack_spec.merge_preinstalls(tmp_path, scenario)


@pytest.mark.parametrize("field", ["namespace", "release"])
@pytest.mark.parametrize("suffix", ["\n", "\0"])
def test_shell_cannot_collapse_two_release_identities(
    tmp_path: Path, field: str, suffix: str
) -> None:
    ambiguous = {**ADDON, field: ADDON[field] + suffix}
    scenario = {
        "id": "ambiguous",
        "product": PRODUCT,
        "capabilities": [pack(tmp_path, "capabilities", "bad", ADDON, ambiguous)],
        "asserts": [],
    }
    with pytest.raises(ValueError, match="invalid Helm.*test/bad"):
        pack_spec.merge_preinstalls(tmp_path, scenario)
