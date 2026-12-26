"""Hermetic checks for WS4 matrix declarations, before scenario generation."""

from pathlib import Path

import pytest
import yaml

from helm_testgrid_matrix.commands.matrix_spec import load_matrix

AXES = """\
axes:
  k8s_version: [v1.31.0, v1.32.0, v1.33.0]
  capabilities: [certificates/cert-manager, ingress-controllers/nginx, service-mesh/istio]
  configurations:
    - security-context/restricted
    - network-policy/default-deny
    - scheduling/node-selector
"""


@pytest.fixture
def matrix(tmp_path: Path) -> Path:
    path = tmp_path / "chart-test/matrix.yaml"
    path.parent.mkdir()
    return path


@pytest.mark.parametrize("strategy", ["full", "pairwise", "curated"])
def test_matrix_spec_preserves_order_and_partial_rules(
    tmp_path: Path, matrix: Path, strategy: str
) -> None:
    text = AXES + f"strategy: {strategy}\n"
    text += """\
exclude:
  - { capabilities: [service-mesh/istio], k8s_version: v1.31.0 }
  - configurations: [scheduling/node-selector, security-context/restricted]
"""
    matrix.write_text(text)
    assert load_matrix(tmp_path) == yaml.safe_load(text)


def test_matrix_spec_defaults_do_not_rewrite_input(tmp_path: Path, matrix: Path) -> None:
    matrix.write_text(AXES)
    assert load_matrix(tmp_path) == {**yaml.safe_load(AXES), "strategy": "pairwise", "exclude": []}
    assert matrix.read_text() == AXES


@pytest.mark.parametrize(
    ("extra", "key"),
    [
        ("exclude: [{k8s_version: v1.31.0}]\nexclude: []", "exclude"),
        ("  k8s_version: [v1.30.0]", "k8s_version"),
        ("exclude: [{k8s_version: v1.31.0, k8s_version: v1.32.0}]", "k8s_version"),
    ],
)
def test_matrix_spec_rejects_overwritten_keys(
    tmp_path: Path, matrix: Path, extra: str, key: str
) -> None:
    matrix.write_text(AXES + extra)
    with pytest.raises(ValueError, match=f"duplicate key '{key}'"):
        load_matrix(tmp_path)


@pytest.mark.parametrize("axis", ["k8s_version", "capabilities", "configurations"])
@pytest.mark.parametrize("condition", ["missing", "empty", "duplicate", "scalar"])
def test_matrix_spec_requires_three_nonempty_unique_lists(
    tmp_path: Path, matrix: Path, axis: str, condition: str
) -> None:
    data = yaml.safe_load(AXES)
    values = data["axes"].pop(axis)
    if condition != "missing":
        data["axes"][axis] = {"empty": [], "duplicate": values * 2, "scalar": values[0]}[condition]
    matrix.write_text(yaml.safe_dump(data))
    with pytest.raises(ValueError, match=axis):
        load_matrix(tmp_path)


@pytest.mark.parametrize(
    ("text", "field"),
    [
        ("strategy: full", "axes"),
        (AXES + "strategy: random", "strategy"),
        (AXES + "excludes: []", "excludes"),
        (AXES + "  providers: [kind]", "providers"),
        (AXES.replace("v1.31.0", "1.31"), "k8s_version"),
        (AXES.replace("v1.31.0", "latest"), "k8s_version"),
        (AXES.replace("service-mesh/istio", "../istio"), "capabilities"),
        (
            AXES.replace("scheduling/node-selector", "{ref: scheduling/node-selector}"),
            "configurations",
        ),
        (AXES + "exclude: {}", "exclude"),
        (AXES + "exclude: [{}]", "exclude"),
        (AXES + "exclude: [{typo: true}]", "typo"),
        (AXES + "exclude: [{k8s_version: [v1.31.0]}]", "k8s_version"),
        (AXES + "exclude: [{capabilities: service-mesh/istio}]", "capabilities"),
        (AXES + "exclude: [{configurations: []}]", "configurations"),
    ],
)
def test_matrix_spec_rejects_invalid_fields(
    tmp_path: Path, matrix: Path, text: str, field: str
) -> None:
    matrix.write_text(text)
    with pytest.raises(ValueError, match=field) as error:
        load_matrix(tmp_path)
    assert str(matrix) in str(error.value)


@pytest.mark.parametrize(
    "selector",
    [
        "k8s_version: v1.30.0",
        "capabilities: [service-mesh/istio, service-mesh/typo]",
        "configurations: [service-mesh/istio]",
    ],
)
def test_matrix_spec_exclusions_must_reference_the_matching_axis(
    tmp_path: Path, matrix: Path, selector: str
) -> None:
    matrix.write_text(AXES + f"exclude:\n  - k8s_version: v1.31.0\n  - {selector}\n")
    with pytest.raises(ValueError, match=rf"exclude\[1\]\.{selector.split(':')[0]}"):
        load_matrix(tmp_path)


@pytest.mark.parametrize("text", [None, "", "axes: [", "[]", AXES + "---\n{}"])
def test_matrix_spec_missing_or_invalid_yaml_names_file(
    tmp_path: Path, matrix: Path, text: str | None
) -> None:
    if text is not None:
        matrix.write_text(text)
    with pytest.raises(ValueError) as error:
        load_matrix(tmp_path)
    assert str(matrix) in str(error.value)
