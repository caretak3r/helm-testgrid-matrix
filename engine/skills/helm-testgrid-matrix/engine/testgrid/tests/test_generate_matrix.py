"""Offline CLI coverage for WS4 scenario generation."""

import json
from itertools import product
from pathlib import Path

import jsonschema
import pytest
import yaml
from typer.testing import CliRunner

from helm_testgrid_matrix.main import app

VERSIONS = ["v1.33.0", "1.30", "v1.31.0"]
CAPS = ["certificates/cert-manager", "ingress-controllers/nginx", "service-mesh/istio"]
CONFIGS = ["security-context/restricted", "network-policy/default-deny", "scheduling/node-selector"]
AXES = {"k8s_version": VERSIONS, "capabilities": CAPS, "configurations": CONFIGS}
OUTPUT = "chart-test/scenarios/generated"
runner = CliRunner()


def declare(project: Path, **overrides: object) -> None:
    path = project / "chart-test/matrix.yaml"
    path.parent.mkdir(exist_ok=True)
    path.write_text(yaml.safe_dump({"axes": AXES, "strategy": "full", **overrides}))


def generate(project: Path) -> list[dict]:
    result = runner.invoke(app, ["generate", "matrix", "--project-dir", str(project)])
    assert result.exit_code == 0, result.output
    paths = sorted((project / OUTPUT).glob("*.yaml"))
    rows = [yaml.safe_load(path.read_bytes()) for path in paths]
    assert [row["id"] for row in rows] == [path.stem for path in paths]
    return rows


def coordinates(rows: list[dict]) -> set[tuple[str, str, str]]:
    return {
        (
            row["cluster"]["k8s_version"],
            row["capabilities"][0]["ref"],
            row["configurations"][0]["ref"],
        )
        for row in rows
    }


def test_full_cartesian_product_is_stable_and_schema_valid(tmp_path: Path) -> None:
    declare(tmp_path)
    rows = generate(tmp_path)
    assert len(rows) == 27
    assert coordinates(rows) == set(product(VERSIONS, CAPS, CONFIGS))
    schema = Path(__file__).resolve().parents[2] / "templates/scenario.schema.json"
    validator = jsonschema.Draft202012Validator(json.loads(schema.read_text()))
    for row in rows:
        validator.validate(row)
        assert row["cluster"]["provider"] == "kind"
        assert len(row["capabilities"]) == len(row["configurations"]) == 1
        assert row["generated_by"]["by"] == "matrix"
        assert row["generated_by"]["skill_version"]
        assert row["tags"] == ["matrix"]
    directory = tmp_path / OUTPUT
    before = {p.name: p.read_bytes() for p in directory.iterdir()}
    assert generate(tmp_path) == rows
    assert before == {p.name: p.read_bytes() for p in directory.iterdir()}


def test_exclusions_refresh_only_owned_scenarios(tmp_path: Path) -> None:
    declare(tmp_path)
    assert len(generate(tmp_path)) == 27
    manual = tmp_path / OUTPUT / "matrix-handwritten.yaml"
    manual.write_text("id: matrix-handwritten\n")
    declare(
        tmp_path,
        exclude=[
            {"k8s_version": VERSIONS[0], "capabilities": CAPS[1:]},
            {"configurations": CONFIGS[1:], "capabilities": [CAPS[0]]},
            {"k8s_version": VERSIONS[2]},
        ],
    )
    rows = generate(tmp_path)
    assert manual.read_text() == "id: matrix-handwritten\n"
    assert coordinates([row for row in rows if row["id"] != manual.stem]) == {
        (VERSIONS[0], CAPS[0], CONFIGS[0]),
        (VERSIONS[1], CAPS[0], CONFIGS[0]),
        *product([VERSIONS[1]], CAPS[1:], CONFIGS),
    }
    declare(tmp_path, exclude=[{"capabilities": CAPS}])
    assert generate(tmp_path) == [{"id": manual.stem}]


def test_curated_expands_matching_positions_on_every_version(tmp_path: Path) -> None:
    declare(
        tmp_path,
        strategy="curated",
        exclude=[{"k8s_version": VERSIONS[0], "capabilities": CAPS[:1]}],
    )
    rows = generate(tmp_path)
    assert len(rows) == 8
    assert coordinates(rows) == {
        (v, c, f) for v in VERSIONS for c, f in zip(CAPS, CONFIGS, strict=True)
    } - {(VERSIONS[0], CAPS[0], CONFIGS[0])}


@pytest.mark.parametrize(
    ("change", "diagnostic"),
    [
        ({"strategy": "curated", "axes": {**AXES, "configurations": CONFIGS[1:]}}, "equal"),
        ({"exclude": [{"capabilities": ["unknown/pack"]}]}, "exclude"),
        ({"axes": {**AXES, "configurations": ["../escape"]}}, "configurations"),
    ],
)
def test_rejects_invalid_inputs_before_writing(
    tmp_path: Path, change: dict, diagnostic: str
) -> None:
    declare(tmp_path, **change)
    result = runner.invoke(app, ["generate", "matrix", "--project-dir", str(tmp_path)])
    assert result.exit_code == 2 and diagnostic in result.stderr
    assert not (tmp_path / OUTPUT).exists()


def all_pairs(points: set[tuple[str, ...]]) -> set[tuple[int, str, int, str]]:
    return {(i, p[i], j, p[j]) for p in points for i in range(len(p)) for j in range(i + 1, len(p))}


def test_omitted_strategy_is_pairwise_and_covers_every_pair(tmp_path: Path) -> None:
    declare(tmp_path, strategy="curated")
    assert len(generate(tmp_path)) == 9
    (tmp_path / "chart-test/matrix.yaml").write_text(yaml.safe_dump({"axes": AXES}))
    rows = generate(tmp_path)
    points = coordinates(rows)
    assert 9 <= len(rows) < 27
    assert all_pairs(points) == all_pairs(set(product(VERSIONS, CAPS, CONFIGS)))
    assert all(row["tags"] == ["matrix"] and "nightly" not in row["tags"] for row in rows)
    schema = Path(__file__).resolve().parents[2] / "templates/scenario.schema.json"
    validator = jsonschema.Draft202012Validator(json.loads(schema.read_text()))
    for row in rows:
        validator.validate(row)


def test_pairwise_output_is_byte_identical_across_runs_and_projects(tmp_path: Path) -> None:
    trees = []
    for name in ("one", "two"):
        project = tmp_path / name
        project.mkdir()
        declare(
            project,
            strategy="pairwise",
            exclude=[{"k8s_version": "1.30", "capabilities": CAPS[2:]}],
        )
        generate(project)
        trees.append({p.name: p.read_bytes() for p in (project / OUTPUT).iterdir()})
    assert trees[0] == trees[1]
    generate(tmp_path / "one")
    assert trees[0] == {p.name: p.read_bytes() for p in (tmp_path / "one" / OUTPUT).iterdir()}


def indexes(rows: list[dict]) -> list[tuple[int, int, int]]:
    return sorted(
        (VERSIONS.index(v), CAPS.index(c), CONFIGS.index(f)) for v, c, f in coordinates(rows)
    )


def test_pairwise_selects_these_exact_combinations(tmp_path: Path) -> None:
    # Pins the greedy tie-break (first row in declaration order) through the CLI.
    declare(tmp_path, strategy="pairwise")
    assert indexes(generate(tmp_path)) == [
        (0, 0, 0), (0, 1, 1), (0, 2, 2), (1, 0, 1), (1, 1, 0),
        (1, 1, 2), (1, 2, 1), (2, 0, 2), (2, 1, 1), (2, 2, 0),
    ]  # fmt: skip


def test_pairwise_honours_exclude_end_to_end(tmp_path: Path) -> None:
    exclude = [
        {"k8s_version": "1.30", "capabilities": CAPS[2:]},
        {"configurations": CONFIGS[1:], "capabilities": CAPS[:1]},
    ]
    declare(tmp_path, strategy="pairwise", exclude=exclude)
    points = coordinates(generate(tmp_path))
    banned = {
        (v, c, f)
        for v, c, f in product(VERSIONS, CAPS, CONFIGS)
        if (v == "1.30" and c == CAPS[2]) or (c == CAPS[0] and f in CONFIGS[1:])
    }
    assert points.isdisjoint(banned)
    # Every pair that an allowed combination can reach is still covered.
    assert all_pairs(points) == all_pairs(set(product(VERSIONS, CAPS, CONFIGS)) - banned)
    assert indexes(generate(tmp_path)) == [
        (0, 0, 0), (0, 1, 1), (0, 2, 2), (1, 0, 0), (1, 1, 0), (1, 1, 1),
        (1, 1, 2), (2, 0, 0), (2, 1, 2), (2, 2, 0), (2, 2, 1),
    ]  # fmt: skip


def test_pairwise_never_replaces_a_hand_written_scenario(tmp_path: Path) -> None:
    declare(tmp_path, strategy="pairwise")
    generate(tmp_path)
    target = sorted((tmp_path / OUTPUT).glob("*.yaml"))[0]
    target.write_text("id: mine\n")
    result = runner.invoke(app, ["generate", "matrix", "--project-dir", str(tmp_path)])
    assert result.exit_code == 2 and "manual or edited" in result.stderr
    assert target.read_text() == "id: mine\n"


def test_project_discovery_and_primary_v2_paths(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    declare(tmp_path, strategy="curated")
    (tmp_path / "helm-testgrid-matrix.yaml").write_text(
        "schema_version: 2\nproject: {name: widget}\nchart_dir: deploy/chart\n"
        "scenarios_dir: primary\nscenario_sources: [vendor]\n"
    )
    monkeypatch.delenv("PROJECT_DIR", raising=False)
    monkeypatch.chdir(tmp_path / "chart-test")
    result = runner.invoke(app, ["generate", "matrix"])
    assert result.exit_code == 0, result.output
    paths = list((tmp_path / "primary/generated").glob("*.yaml"))
    assert len(paths) == 9
    assert yaml.safe_load(paths[0].read_bytes())["product"] == {
        "chart": "deploy/chart",
        "release": "widget",
        "namespace": "widget",
    }
    assert not (tmp_path / OUTPUT).exists()
    assert not (tmp_path / "vendor").exists()


def test_similar_slugs_and_long_refs_keep_separate_ids(tmp_path: Path) -> None:
    caps = ["a-b/c", "a/b-c", "a/" + "b" * 300]
    declare(tmp_path, axes={**AXES, "capabilities": caps})
    assert coordinates(generate(tmp_path)) == set(product(VERSIONS, caps, CONFIGS))


@pytest.mark.parametrize("part", ["scenarios", "scenarios/generated"])
def test_refuses_redirected_output(tmp_path: Path, part: str) -> None:
    declare(tmp_path)
    other = tmp_path / "outside"
    other.mkdir()
    link = tmp_path / "chart-test" / part
    link.parent.mkdir(exist_ok=True)
    link.symlink_to(other, target_is_directory=True)
    result = runner.invoke(app, ["generate", "matrix", "--project-dir", str(tmp_path)])
    assert result.exit_code == 2 and str(link) in result.stderr
    assert not list(other.iterdir())


def test_cannot_overwrite_manual_file_when_directory_listing_is_denied(tmp_path: Path) -> None:
    declare(tmp_path, strategy="curated")
    generate(tmp_path)
    directory = tmp_path / OUTPUT
    manual = next(directory.glob("*.yaml"))
    manual.write_text("id: keep\n")
    directory.chmod(0o300)
    try:
        result = runner.invoke(app, ["generate", "matrix", "--project-dir", str(tmp_path)])
    finally:
        directory.chmod(0o700)
    assert manual.read_text() == "id: keep\n"
    assert result.exit_code == 2


@pytest.mark.parametrize("conflict", ["manual", "edited", "symlink"])
def test_preflights_conflicts_before_replacing_any_output(tmp_path: Path, conflict: str) -> None:
    declare(tmp_path, strategy="curated")
    generate(tmp_path)
    directory = tmp_path / OUTPUT
    path = sorted(directory.glob("*.yaml"))[-1]
    if conflict == "symlink":
        target = tmp_path / "keep.yaml"
        path.rename(target)
        path.symlink_to(target)
    elif conflict == "edited":
        path.write_bytes(path.read_bytes() + b"# custom\n")
    else:
        path.write_text("id: mine\n")
    before = {p.name: p.read_bytes() for p in directory.iterdir()}
    declare(tmp_path)
    result = runner.invoke(app, ["generate", "matrix", "--project-dir", str(tmp_path)])
    assert result.exit_code == 2 and path.name in result.stderr
    assert {p.name: p.read_bytes() for p in directory.iterdir()} == before
    assert path.is_symlink() == (conflict == "symlink")
