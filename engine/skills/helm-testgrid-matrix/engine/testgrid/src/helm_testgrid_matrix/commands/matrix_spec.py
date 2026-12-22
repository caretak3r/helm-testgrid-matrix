"""Read the matrix declaration independently of scenario generation."""

import json
from pathlib import Path
from typing import Literal, TypedDict

import jsonschema
import yaml

from helm_testgrid_matrix.commands.yaml_loader import UniqueKeyLoader

_SCHEMA = Path(__file__).resolve().parents[4] / "templates/matrix.schema.json"


class MatrixSpec(TypedDict):
    axes: dict[str, list[str]]
    strategy: Literal["full", "pairwise", "curated"]
    exclude: list[dict[str, str | list[str]]]


def load_matrix(project: Path) -> MatrixSpec:
    """Load chart-test/matrix.yaml in declaration order or raise ValueError."""
    path = project / "chart-test/matrix.yaml"
    try:
        spec: MatrixSpec = yaml.load(path.read_text(encoding="utf-8"), Loader=UniqueKeyLoader)
    except (OSError, UnicodeError, yaml.YAMLError) as exc:
        raise ValueError(f"{path}: cannot read matrix YAML: {exc}") from exc

    schema = json.loads(_SCHEMA.read_text(encoding="utf-8"))
    try:
        jsonschema.validate(spec, schema)
    except jsonschema.ValidationError as exc:
        raise ValueError(f"{path}: {exc.json_path}: {exc.message}") from exc

    spec.setdefault("strategy", schema["properties"]["strategy"]["default"])
    spec.setdefault("exclude", [])
    # JSON Schema checks the shape. A misspelled selector would silently match nothing.
    for index, rule in enumerate(spec["exclude"]):
        for axis, selector in rule.items():
            values = [selector] if isinstance(selector, str) else selector
            for value in values:
                if value not in spec["axes"][axis]:
                    raise ValueError(
                        f"{path}: exclude[{index}].{axis}: {value!r} is absent from axes.{axis}"
                    )
    return spec
