"""Validate WS1 packs and compose their preinstalls before cluster access."""

import json
import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Literal

import jsonschema
import yaml
from referencing import Registry, Resource

from helm_testgrid_matrix.commands.yaml_loader import UniqueKeyLoader

_ENGINE = Path(__file__).resolve().parents[4]
_TEMPLATES = _ENGINE / "templates"
_SCENARIO = json.loads((_TEMPLATES / "scenario.schema.json").read_text())
_REF = _SCENARIO["$defs"]["pack_ref"]["properties"]["ref"]["pattern"]
_AXES = ("capabilities", "configurations")
# Resolve the same local references as check-jsonschema, without a network resolver.
_VALIDATOR = jsonschema.Draft202012Validator(
    json.loads((_TEMPLATES / "pack.schema.json").read_text()),
    registry=Registry().with_resource("scenario.schema.json", Resource.from_contents(_SCENARIO)),
)


class _PackLoader(UniqueKeyLoader):
    # Match the runner's YAML booleans. PyYAML otherwise converts on/off and yes/no.
    yaml_implicit_resolvers = {
        char: [(tag, rule) for tag, rule in rules if not tag.endswith(":bool") or char in "tTfF"]
        for char, rules in yaml.SafeLoader.yaml_implicit_resolvers.items()
    }


# PyYAML only recognizes exponents in a subset of decimal literals.
_PackLoader.add_implicit_resolver(  # type: ignore[no-untyped-call]
    "tag:yaml.org,2002:float", re.compile(r"^[-+]?\d+(?:\.\d*)?[eE][-+]?\d+$"), list("-+0123456789")
)


@dataclass
class Pack:
    """Scenario inputs plus the checked local source of each referenced file."""

    preinstall: list[dict[str, Any]]
    intents: dict[str, str | bool | int | float]
    asserts: list[dict[str, Any]]
    min_depth: Literal["L2", "L3"]
    fixtures: dict[str, Path]


def _read(path: Path) -> dict[str, Any]:
    if not path.is_file() or path.resolve() != path:
        raise ValueError(f"expected a local file at {path}")
    data = yaml.load(path.read_text(encoding="utf-8"), Loader=_PackLoader)
    if data is None:
        return {}  # Empty registry overlays are valid. Empty packs fail the schema.
    if not isinstance(data, dict):
        raise ValueError(f"expected a mapping at {path}")
    # Pack data must survive JSON transport to the shell, including inline addon values.
    json.dumps(data, allow_nan=False)
    return data


def _check_depth(project: Path, pack: Pack) -> None:
    registry = _read(_ENGINE / "asserts/registry.yaml")
    overlay = project / "chart-test/asserts/registry.yaml"
    if overlay.exists() or overlay.is_symlink():
        registry.update(_read(overlay))

    deepest = "L0"
    for assertion in pack.asserts:
        name = assertion["type"]
        depth = registry.get(name)
        if depth == "dynamic":
            continue  # The script's actual depth is unknown until execution.
        if depth not in ("L0", "L1", "L2", "L3"):
            raise ValueError(f"missing or invalid registry depth for {name}")
        deepest = max(deepest, depth)
    if deepest < pack.min_depth:
        raise ValueError(f"pack requires at least one {pack.min_depth} or deeper assertion")


def _fixtures(directory: Path, pack: Pack) -> dict[str, Path]:
    fixtures: dict[str, Path] = {}

    def add(name: str, *, executable: bool = False) -> None:
        path = directory / name
        if (
            not re.fullmatch(r"fixtures/(?:[\w.-]+/)*[\w.-]+", name)
            or ".." in path.parts
            or path.resolve() != path
            or not path.is_file()
        ):
            raise ValueError(f"missing or unsafe pack fixture: {name}")
        if executable and not os.access(path, os.X_OK):
            raise ValueError(f"pack fixture must be executable: {name}")
        fixtures[name] = path

    for item in pack.preinstall:
        if item.get("kind") == "raw_manifest":
            if not item["path"].startswith("https://"):
                add(item["path"])
        elif isinstance(item.get("values"), str):
            add(item["values"])
    for assertion in pack.asserts:
        if assertion["type"] == "policy-denies-violation":
            add(assertion["violating_fixture"])
            add(assertion["compliant_fixture"])
        elif assertion["type"] == "smoke-script":
            add(assertion["path"], executable=True)
    return fixtures


def load_pack(project: Path, axis: str, ref: str, *, product_namespace: str) -> Pack:
    """Prefer a complete consumer pack. Never mix it with files from the engine."""
    if axis not in _AXES or not re.fullmatch(_REF, ref):
        raise ValueError(f"invalid pack reference: {axis}/{ref}")
    project = project.resolve()
    directory = project / "chart-test/packs" / axis / ref
    if not directory.exists() and not directory.is_symlink():
        directory = _ENGINE / "packs" / axis / ref
    manifest = directory / "pack.yaml"
    try:
        data = _read(manifest)
        _VALIDATOR.validate(data)
        pack = Pack(
            preinstall=data["preinstall"],
            intents=data["intents"],
            asserts=data["asserts"],
            min_depth=data["min_depth"],
            fixtures={},
        )
        _check_depth(project, pack)
        pack.fixtures = _fixtures(directory, pack)
        for item in (*pack.preinstall, *pack.asserts):
            if item.get("namespace") == "$product":
                item["namespace"] = product_namespace
        return pack
    except jsonschema.ValidationError as exc:
        raise ValueError(f"{manifest}: invalid field at {exc.json_path}") from exc
    except (OSError, TypeError, ValueError, yaml.YAMLError) as exc:
        raise ValueError(f"{manifest}: {exc}") from exc


def _release_key(item: dict[str, Any], source: str) -> tuple[str, str]:
    key = (item["namespace"], item["release"])
    # Bash command substitution drops NULs and trailing newlines.
    if not all(part and part.isprintable() for part in key):
        raise ValueError(f"invalid Helm namespace or release in {source}")
    return key


def merge_preinstalls(project: Path, scenario: dict[str, Any]) -> list[dict[str, Any]]:
    """Keep explicit prerequisites first, then follow the authored axis and list order."""
    try:
        jsonschema.Draft202012Validator(_SCENARIO).validate(scenario)
    except jsonschema.ValidationError as exc:
        raise ValueError(f"invalid scenario field at {exc.json_path}") from exc

    product = scenario["product"]
    namespace = product["namespace"]
    owners = {_release_key(product, "product"): "product"}
    merged: list[dict[str, Any]] = []

    def append(item: dict[str, Any], source: str) -> None:
        if item.get("kind") != "raw_manifest":
            key = _release_key(item, source)
            if key in owners:
                raise ValueError(
                    f"preinstall conflict for {key[0]}/{key[1]}: {owners[key]} and {source}"
                )
            owners[key] = source
        merged.append(item)

    for i, item in enumerate(scenario.get("cluster", {}).get("preinstall", [])):
        append(item, f"cluster.preinstall[{i}]")
    for axis, refs in scenario.items():
        if axis not in _AXES:
            continue
        for index, entry in enumerate(refs):
            ref = entry["ref"]
            pack = load_pack(project, axis, ref, product_namespace=namespace)
            for i, item in enumerate(pack.preinstall):
                # The shell resolves relative paths against the project, not the pack.
                field = "path" if item.get("kind") == "raw_manifest" else "values"
                name = item.get(field)
                if isinstance(name, str) and name in pack.fixtures:
                    item = {**item, field: str(pack.fixtures[name])}
                append(item, f"{axis}[{index}] ({ref}).preinstall[{i}]")
    return merged


if __name__ == "__main__":
    # Emit only the inputs needed for --preinstall-only, after validating every pack.
    try:
        scenario = _read(Path(sys.argv[2]).resolve())
        if any(scenario.get(axis, []) != [] for axis in _AXES):
            items = merge_preinstalls(Path(sys.argv[1]), scenario)
            print(json.dumps({"id": scenario["id"], "cluster": {"preinstall": items}}))
    except (OSError, TypeError, ValueError, yaml.YAMLError) as exc:
        sys.exit(f"ERROR: unresolved scenario pack references in {sys.argv[2]}: {exc}")
