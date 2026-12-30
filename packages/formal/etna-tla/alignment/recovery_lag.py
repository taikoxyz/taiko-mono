"""Resume recovered stores on a second L1 reader that has yet to finalize the recovery."""

from collections import namedtuple

from check import changed, tlc
from recovery_reorg import SCENARIO
from restart import compare
from snapshot_reorg import run_node
from wait import index as by_input

MODULE = "RecoveryLagTrace"
# B plan -> blocks that actually start a generation. Hold the second
# reader at any earlier depth. Let it reach the writer or jump to B3.
WRITERS = {1: (3,), 2: (1,), 4: (3,), 6: (1, 3), 10: (2,), 12: (2, 3)}
GRID = {(p, 9, plan, writer, behind, release)
        for p in (0, 2) for plan, blocks in WRITERS.items() for writer in blocks
        for behind in range(writer) for release in {writer, 3}}
NATIVE = {k for k in GRID if (k[0] // 2 + sum(k[2:])) % 2}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix old new writer behind release event stored cut depth generation "
                       "phase target evidence cold published")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:6])
    for key, rows in logs.items():
        if [r.event for r in rows] != [1, 2, 3]:
            raise SystemExit(f"Incomplete lagging L1 history for {key}")
    return logs


def match_finality(forks, logs):
    for key, rows in logs.items():
        branch = forks.get(key[:3], ())
        writer, behind, release = key[3:]
        if len(branch) != 5 or branch[writer+1].recovery != writer:
            raise SystemExit(f"Missing recovery at {key}")
        fixed = branch[writer+1]
        for row, depth in zip(rows, (behind, behind, release), strict=True):
            view = branch[depth+1]
            if ((row.stored, row.cut, row.depth, row.generation) !=
                    (fixed.generation, fixed.start, view.depth, view.generation)):
                raise SystemExit(f"Recovery home or L1 reader disagrees for {key} at {row.event}")


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[7:]:
                other = (2 if field == "cut" else 1) if getattr(row, field) == 0 else 0
                yield changed(rows, i, **{field: other})


def observe(client, *, traces, model=None):
    case = "recovery_node::recovery_lag::"
    if model is None:
        return index(run_node(client, case + "native", Row, traces), NATIVE)
    if model.keys() != GRID:
        raise SystemExit("Missing lagging L1 inputs")
    return index(run_node(client, case + "driven", Row, traces,
                          ETNA_RECOVERY_LAG=sorted(DRIVEN.intersection(model))), DRIVEN)


def replay(jar, client, forks, *, traces=False):
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    native = observe(client, traces=traces)
    driven = observe(client, traces=traces, model=model)
    match_finality(forks, {**native, **driven})
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="ABCI lag", control_batch=90,
            control_key=lambda t: t[0][:6])
