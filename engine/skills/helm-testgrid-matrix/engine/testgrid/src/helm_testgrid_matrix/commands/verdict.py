"""Artifact-authoritative verdict classification.

The invariant: no result.yaml means never PASS. A verdict comes from the
scenario's own result.yaml; absence of result.yaml is never classified as PASS.
"""

import glob
import re
from collections.abc import Collection
from pathlib import Path

import yaml

CLOUD_PROVIDERS = frozenset({"gke", "eks", "aks"})

# run-scenario.sh names run dirs scenario-<id>-<YYYYmmdd-HHMMSS>[-<n>]
_RUN_SUFFIX = re.compile(r"^(\d{8}-\d{6})(?:-(\d+))?$")


def scenario_id_of(scenario_path: Path) -> str:
    """The scenario's `id:` field (yaml.safe_load), falling back to the
    file stem on parse failure or missing id. run-scenario.sh names the
    result dir scenario-<id>-<ts>, so the id — not the stem — is the key.
    """
    try:
        with scenario_path.open("r", encoding="utf-8") as f:
            data = yaml.safe_load(f)
            if data and "id" in data:
                return str(data["id"])
    except Exception:
        pass
    return scenario_path.stem


def result_dirs(search_root: Path, scenario_id: str) -> list[Path]:
    """This scenario's run dirs under search_root, oldest first.

    Only exact ``scenario-<id>-<ts>[-n]`` names match, so id ``a`` never picks
    up a run of id ``a-b``.
    """
    prefix = f"scenario-{scenario_id}-"
    found: list[tuple[str, int, Path]] = []
    for p in search_root.glob(glob.escape(prefix) + "*"):
        m = _RUN_SUFFIX.match(p.relative_to(search_root).as_posix()[len(prefix) :])
        if m and p.is_dir():
            found.append((m.group(1), int(m.group(2) or 0), p))
    return [p for _, _, p in sorted(found)]


def read_result_field(
    search_root: Path, scenario_id: str, field: str, *, ignore: Collection[Path] = ()
) -> str | None:
    """Top-level *field* of the result.yaml of the newest result_dirs() entry not in *ignore*.

    Pass the dirs that existed before a run as *ignore* so a stale result
    from an earlier run is never read as this run's verdict.
    Return the stripped string or None. Fail closed if the newest result
    is missing, unreadable, or malformed, or the field is empty.
    """
    matching = [p for p in result_dirs(search_root, scenario_id) if p not in ignore]
    if not matching:
        return None

    result_file = matching[-1] / "result.yaml"

    try:
        doc = yaml.safe_load(result_file.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, yaml.YAMLError):
        return None

    if not isinstance(doc, dict):
        return None
    value = doc.get(field, "")
    if not isinstance(value, str):
        return None
    return value.strip() or None


def read_result_status(
    search_root: Path, scenario_id: str, *, ignore: Collection[Path] = ()
) -> str | None:
    """The ``status`` of read_result_field()."""
    return read_result_field(search_root, scenario_id, "status", ignore=ignore)


def classify(status: str | None, *, cloud_provider: bool) -> str:
    """PASS → "PASS"; SKIP → "SKIP"; INTERRUPTED → "INTERRUPTED";
    None with cloud_provider → "AUTHORED"; FAIL, None, or anything
    unrecognized → "FAIL".
    """
    if status == "PASS":
        return "PASS"
    if status == "SKIP":
        return "SKIP"
    if status == "INTERRUPTED":
        return "INTERRUPTED"
    if status is None and cloud_provider:
        return "AUTHORED"
    return "FAIL"


def is_cloud_scenario(scenario_path: Path) -> bool:
    """Reading .cluster.provider via yaml.safe_load (parse failure → False)."""
    try:
        with scenario_path.open("r", encoding="utf-8") as f:
            data = yaml.safe_load(f)
            if data and "cluster" in data and isinstance(data["cluster"], dict):
                provider = data["cluster"].get("provider")
                return provider in CLOUD_PROVIDERS
    except Exception:
        pass
    return False
