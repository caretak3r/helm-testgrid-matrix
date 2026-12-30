"""Profile and addon manifests for the Run profile page.

Reads ``engine/profiles/presets.yaml`` and ``engine/profiles/addons.yaml``, the
same files ``cts_validate_profile`` reads, so the dashboard never keeps its own
copy of the lists or the conflict rules.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

import yaml

#: Absolute path to ``engine/profiles``, resolved relative to this module.
DEFAULT_PROFILES_DIR: Path = Path(__file__).parents[3] / "profiles"


def _string_list(value: object, what: str) -> list[str]:
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        raise ValueError(f"{what} must be a list of strings")
    return list(value)


def load_profile_manifest(profiles_dir: Path | None = None) -> dict[str, Any]:
    """Return ``presets``, ``addons``, ``cnis``, ``istio_modes`` and ``conflicts``.

    Raises ``OSError``, ``yaml.YAMLError`` or ``ValueError`` when a file is
    missing, unparsable or not shaped like the validator expects.
    """
    base = profiles_dir or DEFAULT_PROFILES_DIR
    presets = yaml.safe_load((base / "presets.yaml").read_text(encoding="utf-8"))
    matrix = yaml.safe_load((base / "addons.yaml").read_text(encoding="utf-8"))
    if not isinstance(presets, dict) or not isinstance(matrix, dict):
        raise ValueError("profile manifests must be mappings")
    conflicts = matrix.get("conflicts")
    if not isinstance(conflicts, list):
        raise ValueError("conflicts must be a list of pairs")
    return {
        "presets": {
            str(name): _string_list(members, "preset") for name, members in presets.items()
        },
        "addons": _string_list(matrix.get("addons"), "addons"),
        "cnis": _string_list(matrix.get("cnis"), "cnis"),
        "istio_modes": _string_list(matrix.get("istio_modes"), "istio_modes"),
        "conflicts": [_string_list(pair, "conflict pair") for pair in conflicts],
    }
