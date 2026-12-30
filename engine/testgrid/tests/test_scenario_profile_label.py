"""Guard the `unsupported_under_profile` scenario label.

dispatch-swarm.sh --profile reads this label to record a SKIP. A misspelled key
is silently ignored and the scenario then runs and fails under a profile, so the
key is checked for near-misses and every reason must be a non-empty string.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

import pytest
import yaml

LABEL = "unsupported_under_profile"
REPO_ROOT = Path(__file__).resolve().parents[3]


def _scenario_files(root: Path) -> list[Path]:
    # dispatch-swarm.sh reads both extensions
    return sorted(
        f
        for pattern in ("*.yaml", "*.yml")
        for f in root.glob(f"examples/**/chart-test/scenarios/**/{pattern}")
    )


SCENARIO_FILES = _scenario_files(REPO_ROOT)


def _distance(a: str, b: str) -> int:
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[-1]


def _normalise(key: object) -> str:
    return str(key).casefold().replace("-", "_").replace(" ", "_").strip("_")


def _label_problems(labels: Any) -> list[str]:
    if not isinstance(labels, dict):
        return []
    found = []
    for key, value in labels.items():
        if key == LABEL:
            if not isinstance(value, str) or not value.strip():
                found.append(f"{LABEL} must be a non-empty string reason, got {value!r}")
        elif _distance(_normalise(key), LABEL) <= 2:
            found.append(f"label {key!r} looks like a typo of {LABEL}")
    return found


def test_scenarios_found() -> None:
    assert len(SCENARIO_FILES) > 100


@pytest.mark.parametrize("path", SCENARIO_FILES, ids=lambda p: p.stem)
def test_scenario_label_is_valid(path: Path) -> None:
    doc = yaml.safe_load(path.read_text())
    assert _label_problems(doc.get("labels") if isinstance(doc, dict) else None) == []


def test_typo_of_the_label_is_reported() -> None:
    assert _label_problems({"unsupported_under_profil": "x"})
    assert _label_problems({"unsuported_under_profile": "x"})
    assert _label_problems({"unsupported-under-profile": "x"})
    assert _label_problems({"UNSUPPORTED_UNDER_PROFILE": "x"})
    assert _label_problems({"Unsupported_Under_Profile": "x"})
    assert _label_problems({" unsupported_under_profile": "x"})
    assert _label_problems({"unsupported_under_profile ": "x"})


def test_scan_includes_yml_files(tmp_path: Path) -> None:
    d = tmp_path / "examples" / "c" / "chart-test" / "scenarios"
    d.mkdir(parents=True)
    (d / "a.yaml").write_text("{}")
    (d / "b.yml").write_text("{}")
    assert [p.name for p in _scenario_files(tmp_path)] == ["a.yaml", "b.yml"]


@pytest.mark.parametrize("reason", ["", "  ", None, True, 3, ["x"]])
def test_reason_must_be_a_non_empty_string(reason: object) -> None:
    assert _label_problems({LABEL: reason})


def test_valid_labels_pass() -> None:
    assert _label_problems({LABEL: "fixed SAN", "customer": "any", "profile": "tls"}) == []
    assert _label_problems(None) == []
