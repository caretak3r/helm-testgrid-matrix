"""Deterministic pairwise (2-way) test selection without a seed or a dependency."""

import heapq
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

    The output depends on the declared order of each axis and of its values: a
    reordered axis can select different rows. The input fully decides the output:
    no random numbers, no hash order.

    Step 3 keeps a heap of (-gain, row index). A row's gain only falls, so a popped
    entry whose stored gain is still current is the best row. The tie rule holds
    because the row index is part of the key.
    shortcut: step 1 builds the full product, so memory grows with its size. Switch to
    IPOG when the product has more than about 10^5 rows.
    """
    rows = [row for row in product(*axes) if allowed(row)]
    slots = list(combinations(range(len(axes)), 2))
    if not slots:  # A single axis has no pairs, so every value is its own row.
        return rows

    # Number each pair once. A repeated value on an axis keeps one number.
    position = [{value: n for n, value in enumerate(dict.fromkeys(axis))} for axis in axes]
    widths = [len(p) for p in position]
    base, total = [], 0
    for i, j in slots:
        base.append(total)
        total += widths[i] * widths[j]
    ids = [
        tuple(
            b + position[i][row[i]] * widths[j] + position[j][row[j]]
            for b, (i, j) in zip(base, slots, strict=True)
        )
        for row in rows
    ]
    uncovered = bytearray(total)
    for row_ids in ids:
        for pair in row_ids:
            uncovered[pair] = 1
    left = sum(uncovered)

    heap = [(-len(slots), k) for k in range(len(rows))]  # Already ordered: a valid heap.
    chosen: list[int] = []
    while left:
        stored, k = heapq.heappop(heap)
        gain = sum(uncovered[pair] for pair in ids[k])
        if gain != -stored:
            heapq.heappush(heap, (-gain, k))
            continue
        chosen.append(k)
        for pair in ids[k]:
            left -= uncovered[pair]
            uncovered[pair] = 0
    return [rows[k] for k in sorted(chosen)]
