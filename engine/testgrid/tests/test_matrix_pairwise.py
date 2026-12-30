"""Offline coverage proof for the pairwise row generator."""

import json
import os
import subprocess
import sys
import time
from itertools import combinations, product
from pathlib import Path

import pytest

from helm_testgrid_matrix.commands.matrix_pairwise import pairwise


def axes_of(*sizes: int) -> list[list[str]]:
    return [[f"a{i}v{n}" for n in range(size)] for i, size in enumerate(sizes)]


def pairs_of(rows: list[tuple[str, ...]]) -> set[tuple[int, str, int, str]]:
    return {(i, r[i], j, r[j]) for r in rows for i, j in combinations(range(len(r)), 2)}


@pytest.mark.parametrize(
    "sizes", [(1, 1, 1), (2, 2), (3, 1, 2), (1, 4), (4, 3, 3, 2, 2), (5, 1, 4, 2, 3)]
)
def test_every_pair_of_any_two_axes_is_covered(sizes: tuple[int, ...]) -> None:
    axes = axes_of(*sizes)
    rows = pairwise(axes, lambda _: True)
    assert pairs_of(rows) == pairs_of(list(product(*axes)))
    assert len(rows) == len(set(rows))
    assert pairwise(axes, lambda _: True) == rows
    if len(sizes) > 3:
        assert len(rows) < len(list(product(*axes)))


def test_single_axis_lists_every_value() -> None:
    assert pairwise([["x", "y"]], lambda _: True) == [("x",), ("y",)]


def test_excluded_rows_never_appear_and_unreachable_pairs_are_dropped() -> None:
    axes = axes_of(3, 3, 2)
    banned = lambda row: row[0] == "a0v0" and row[1] == "a1v0"  # noqa: E731
    rows = pairwise(axes, lambda row: not banned(row))
    assert not any(banned(row) for row in rows)
    reachable = pairs_of([row for row in product(*axes) if not banned(row)])
    assert pairs_of(rows) == reachable
    assert (0, "a0v0", 1, "a1v0") not in reachable


GOLDEN = Path(__file__).parent / "fixtures/pairwise_golden.json"
# One snippet drives every golden case, so the in-process and per-seed runs share one reader.
RUN_GOLDEN = """
import json, sys
from helm_testgrid_matrix.commands.matrix_pairwise import pairwise

def banned(rules, row):
    return any(all(row[int(k)] in v for k, v in r.items()) for r in rules)

cases = json.load(open(sys.argv[1]))["cases"]
print(json.dumps({
    c["name"]: pairwise(c["axes"], lambda row, c=c: not banned(c["exclude"], row))
    for c in cases
}))
"""


def golden_rows() -> dict[str, list[list[str]]]:
    return {c["name"]: c["rows"] for c in json.loads(GOLDEN.read_text())["cases"]}


@pytest.mark.parametrize("seed", ["0", "1", "2", "3", "4", "5"])
def test_rows_match_the_golden_file_for_every_hash_seed(seed: str) -> None:
    # The golden holds the exact rows and their order, so a changed tie-break, a
    # reversed output or a different cover step shows up as a diff.
    result = subprocess.run(
        [sys.executable, "-c", RUN_GOLDEN, str(GOLDEN)],
        env={**os.environ, "PYTHONHASHSEED": seed},
        capture_output=True,
        text=True,
        check=True,
    )
    assert json.loads(result.stdout) == golden_rows()


@pytest.mark.parametrize("sizes", [(40, 40, 40), (10, 10, 10, 10, 10)])
def test_scaled_input_finishes_quickly_and_covers_every_pair(sizes: tuple[int, ...]) -> None:
    axes = axes_of(*sizes)
    start = time.perf_counter()
    rows = pairwise(axes, lambda _: True)
    # The cover step took 40 s on 40x40x40 before it used pair indexes; this is 0.1 s.
    assert time.perf_counter() - start < 10
    assert len(pairs_of(rows)) == sum(a * b for a, b in combinations(sizes, 2))
