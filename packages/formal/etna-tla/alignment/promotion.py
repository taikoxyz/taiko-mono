"""Schedules and observations for the launcher checks in persistence.py."""

from collections import namedtuple

from check import changed
from wait import index as by_input

MODULE = "PromotionTrace"
SCENARIO = "Promotion"
INITIAL = "InitialPromotion"
Row = namedtuple("Row", "initial target poll cut event head block state gate result replayed")
ORDER = {
    (4, 4): (1, 2, 3, 4, 6, 7, 8),
    (4, 5): (1, 2, 3, 4, 6, 5, 7, 8),
    (5, 5): (1, 2, 3, 4, 5, 6, 7, 8),
}
DRIVEN = {(a, b, *timing) for a, b in [(7, 7), (7, 11)] for timing in ORDER}
NATIVE = {(a, b, *timing) for a, b in [(7, 7), (7, 12), (1001, 1001), (1001, 1006)]
          for timing in ORDER}


def index(histories, expected=DRIVEN):
    logs = by_input(histories, expected, inputs=lambda row: row[:4])
    for key, rows in logs.items():
        if tuple(row.event for row in rows) != ORDER[key[2:]]:
            raise SystemExit(f"Incomplete or reordered promotion history for {key}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            for name in Row._fields[5:]:
                yield changed(rows, i, **{name: getattr(row, name) ^ 1})
        if rows[-1].result == 2:
            yield changed(rows, state=rows[-1].target, result=1, replayed=1)
        elif rows[0].initial == rows[0].target and rows[0].cut == 4:
            yield changed(rows, state=0, result=2, replayed=0)
        if rows[0].cut == 5:
            # Move the poll across the save. Keep both individual rows
            # internally consistent with the new order.
            a, b = rows[4:6]
            if a.event == 6:
                yield (*rows[:4], b, a._replace(state=b.state), *rows[6:])
            else:
                yield (*rows[:4], b._replace(state=rows[3].state), a, *rows[6:])
