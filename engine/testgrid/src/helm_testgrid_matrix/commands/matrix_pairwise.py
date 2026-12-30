"""Deterministic pairwise (2-way) test selection without a seed or a dependency."""

from collections.abc import Callable, Sequence
from itertools import combinations, product

Row = tuple[str, ...]


def pairwise(axes: Sequence[Sequence[str]], allowed: Callable[[Row], bool]) -> list[Row]:
    """Return rows so that every reachable value pair of any two axes occurs in some row.

    Algorithm (greedy set cover over the allowed rows):
    1. List every allowed row of the cartesian product in declaration order.
    2. List every value pair of two axes that occurs in at least one allowed row.
       A pair that only excluded rows can reach is not required.
    3. Repeat until no pair is left: choose the row that covers the most uncovered pairs.
       The first row in declaration order wins a tie. Remove the pairs of that row.
    4. Return the chosen rows in declaration order.

    The input fully decides the output: no random numbers, no hash order.
    shortcut: step 1 builds the full product, so memory grows with its size. Switch to
    IPOG when the product has more than about 10^5 rows.
    """
    rows = [row for row in product(*axes) if allowed(row)]
    slots = list(combinations(range(len(axes)), 2))

    def pairs(row: Row) -> list[tuple[int, int, str, str]]:
        return [(i, j, row[i], row[j]) for i, j in slots]

    if not slots:  # A single axis has no pairs, so every value is its own row.
        return rows
    uncovered = {pair for row in rows for pair in pairs(row)}
    chosen: list[int] = []
    while uncovered:
        best = max(
            range(len(rows)), key=lambda k: (len(uncovered.intersection(pairs(rows[k]))), -k)
        )
        chosen.append(best)
        uncovered.difference_update(pairs(rows[best]))
    return [rows[k] for k in sorted(chosen)]
