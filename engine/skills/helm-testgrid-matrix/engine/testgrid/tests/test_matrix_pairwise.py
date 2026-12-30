"""Offline coverage proof for the pairwise row generator."""

import os
import subprocess
import sys
from itertools import combinations, product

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


def test_rows_do_not_depend_on_the_hash_seed() -> None:
    code = (
        "from helm_testgrid_matrix.commands.matrix_pairwise import pairwise;"
        "print(pairwise([['a','b','c'],['x','y','z'],['p','q']], lambda _: True))"
    )
    outputs = {
        subprocess.run(
            [sys.executable, "-c", code],
            env={**os.environ, "PYTHONHASHSEED": seed},
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        for seed in ("1", "2", "3")
    }
    assert len(outputs) == 1
