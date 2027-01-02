"""Compare a live generation-zero worker, an offline home and fresh starts on each selected fork."""

from collections import namedtuple

import recovery_reorg
from check import changed, tlc
from recovery_reorg import SCENARIO
from restart import compare
from snapshot_reorg import run_node
from wait import index as by_input

MODULE = "RecoveryNodeTrace"
GRID = {(*k, delay) for k in recovery_reorg.GRID for delay in (0, 1)}
NATIVE = {k for k in GRID if (k[0] // 2 + sum(k[1:])) % 2}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix old new delay event checkpoint generation phase depth target "
                 "read evidence offline installed cut")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:4])
    for key, rows in logs.items():
        if [r.event for r in rows] != list(range(1, 8)):
            raise SystemExit(f"Incomplete recovery node history for {key}")
    return logs


def match_finality(forks, logs):
    # The worker may retain an older target. The underlying chain must
    # still agree with the lander at P, P, B1, B2, B3 and both late ticks.
    if {key[:3] for key in logs} != forks.keys():
        raise SystemExit("Recovery and node inputs differ")
    for key, rows in logs.items():
        branch = forks[key[:3]]
        if len(branch) != 5:
            raise SystemExit(f"Incomplete recovery fork for {key}")
        for node, prior in zip(rows, (*branch, branch[-1], branch[-1]), strict=True):
            if (node.checkpoint, node.generation) != (prior.checkpoint, prior.generation):
                raise SystemExit(f"Finalized fork disagrees for {key} at {node.event}")


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[5:]:
                value = getattr(row, field)
                if field in ("checkpoint", "target", "cut"):
                    other = 2 if value == 0 else 0
                elif field in ("phase", "offline"):
                    other = value % 3 + 1
                else:
                    other = 1 if value == 0 else 0
                yield changed(rows, i, **{field: other})


def observe(client, *, traces, model=None):
    if model is None:
        return index(run_node(client, "recovery_node::native", Row, traces), NATIVE)
    if model.keys() != GRID:
        raise SystemExit("Missing recovery node inputs")
    return index(run_node(client, "recovery_node::driven", Row, traces,
                          ETNA_RECOVERY_NODE=sorted(DRIVEN.intersection(model))), DRIVEN)


def replay(jar, client, forks, *, traces=False):
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    native = observe(client, traces=traces)
    driven = observe(client, traces=traces, model=model)
    match_finality(forks, {**native, **driven})
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="ABCI recovery", control_batch=77,
            control_key=lambda t: t[0][:4])
