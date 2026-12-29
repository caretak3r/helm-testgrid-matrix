"""Expand WS1 packs into an executable scenario before cluster access."""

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
_ASSERTION_FILES = {
    "smoke-script": ("path",),
    "policy-denies-violation": ("violating_fixture", "compliant_fixture"),
}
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
        for field in _ASSERTION_FILES.get(assertion["type"], ()):
            add(assertion[field], executable=assertion["type"] == "smoke-script")
    return fixtures


def list_packs(project: Path) -> list[tuple[str, str]]:
    """Every pack `load_pack` can resolve: the engine's and the project's, as (axis, ref)."""
    found: set[tuple[str, str]] = set()
    for root in (_ENGINE / "packs", project.resolve() / "chart-test/packs"):
        for axis in _AXES:
            for manifest in (root / axis).rglob("pack.yaml"):
                ref = manifest.parent.relative_to(root / axis).as_posix()
                if re.fullmatch(_REF, ref):
                    found.add((axis, ref))
    return sorted(found)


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


def _validate_scenario(scenario: dict[str, Any]) -> None:
    try:
        jsonschema.Draft202012Validator(_SCENARIO).validate(scenario)
    except jsonschema.ValidationError as exc:
        raise ValueError(f"invalid scenario field at {exc.json_path}") from exc


def compose_scenario(
    project: Path, scenario: dict[str, Any], base: Path | None = None
) -> tuple[dict[str, Any], list[str]]:
    """Return a standalone scenario and the pack owning each leading assertion.

    Assertion file paths are relative to base, the runner's PROJECT_DIR (default: project).
    """
    _validate_scenario(scenario)
    project = project.resolve()
    base = (base or project).resolve()
    product = scenario["product"]
    namespace = product["namespace"]
    owners = {_release_key(product, "product"): "product"}
    merged: list[dict[str, Any]] = []
    checks: list[dict[str, Any]] = []
    sources: list[str] = []
    intents: dict[str, Any] = {}
    requested_by: dict[str, str] = {}

    def request(values: dict[str, Any], source: str) -> None:
        for key, value in values.items():
            # Python compares True equal to 1. Helm receives different JSON types.
            if key in intents and (type(intents[key]) is not type(value) or intents[key] != value):
                raise ValueError(f"intent conflict for {key}: {requested_by[key]} and {source}")
            requested_by.setdefault(key, source)
            intents[key] = value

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
    if not any(scenario.get(axis) for axis in _AXES):
        return scenario, []
    for axis, refs in scenario.items():
        if axis not in _AXES:
            continue
        for index, entry in enumerate(refs):
            ref = entry["ref"]
            pack = load_pack(project, axis, ref, product_namespace=namespace)
            source = f"{axis}/{ref}"
            request(pack.intents, source)
            for check in pack.asserts:
                # Smoke and admission probes read paths relative to the runner's PROJECT_DIR.
                fields = _ASSERTION_FILES.get(check["type"], ())
                paths = {k: os.path.relpath(pack.fixtures[check[k]], base) for k in fields}
                checks.append({**check, **paths})
                sources.append(source)
            for i, item in enumerate(pack.preinstall):
                # The shell resolves relative paths against the project, not the pack.
                field = "path" if item.get("kind") == "raw_manifest" else "values"
                name = item.get(field)
                if isinstance(name, str) and name in pack.fixtures:
                    item = {**item, field: str(pack.fixtures[name])}
                append(item, f"{axis}[{index}] ({ref}).preinstall[{i}]")
    request(product.get("intents", {}), "product.intents")
    expanded = {key: value for key, value in scenario.items() if key not in _AXES}
    expanded["cluster"] = {"provider": "kind", **scenario.get("cluster", {}), "preinstall": merged}
    expanded["product"] = {**product, "intents": intents}
    expanded["asserts"] = checks + scenario["asserts"]
    # With the references gone, the v1 cluster and nonempty assertion rules apply.
    _validate_scenario(expanded)
    return expanded, sources


def merge_preinstalls(project: Path, scenario: dict[str, Any]) -> list[dict[str, Any]]:
    expanded, _ = compose_scenario(project, scenario)
    return list(expanded["cluster"].get("preinstall", []))


if __name__ == "__main__":
    try:
        scenario = _read(Path(sys.argv[2]).resolve())
        if any(scenario.get(axis, []) != [] for axis in _AXES):
            expanded, sources = compose_scenario(
                Path(sys.argv[1]), scenario, Path(sys.argv[3]) if len(sys.argv) > 3 else None
            )
            print(json.dumps({"scenario": expanded, "assertion_packs": sources}))
        else:
            # A YAML merge can trigger inspection even without pack references.
            print("null")
    except (OSError, TypeError, ValueError, yaml.YAMLError) as exc:
        sys.exit(f"ERROR: unresolved scenario pack references in {sys.argv[2]}: {exc}")
