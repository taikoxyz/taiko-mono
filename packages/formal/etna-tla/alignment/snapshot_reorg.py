"""Compare each cut across a switch between two RpcLandingSource requests."""

import json
import os
from collections import namedtuple

from check import changed, run, tlc
from publication import parse
from restart import compare
from wait import index as by_input

MODULE = "SnapshotReorgTrace"
SCENARIO = "Backpressure"
GO_TEST = "fork_rpc_test.go"
# Reuse the first four inputs from ReorgTrace. Fix route 2 so the
# original wins, and vary both the second head and landing time.
GRID = {(p, 2, a, land, b, late, split)
        for p in (0, 2) for a in (1, 3) for b in (1, 3)
        for land in (0, 1) for late in (0, 1) for split in range(8)
        if not late or (land and a < b)}
NATIVE = {k for k in GRID if (k[0] // 2 + k[2] // 2 + k[3] + k[4] // 2 + k[5] + k[6]) % 2}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix route depth branch depth_b late split attempt calls number pin seen result tip")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:7])
    for key, rows in logs.items():
        if tuple(row.attempt for row in rows) != (1, 2):
            raise SystemExit(f"Expected a snapshot and a new read on B for {key}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[8:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        if rows[0].result == 3 and rows[0].seen != 5:
            yield changed(rows, 0, result=1, tip=rows[0].seen)
        if rows[0].pin == 3:
            yield (rows[1]._replace(attempt=1), rows[1])


def check_runner(lines, inputs):
    expected = [f"ETNA-SCAN {p} 0 0 Waiting" if split == 0 else f"ETNA-SCAN {p} 1 1 Rebuild"
                for p, _, _, _, _, late, split in inputs if late and split <= 1]
    if sorted(line for line in lines if line.startswith("ETNA-SCAN")) != sorted(expected):
        raise SystemExit("Missing, repeated or unexpected delayed landing observation")


def run_fork(client, executable, case, row_type, traces, *, runner=None, clock=None, **inputs):
    workspace = (client / "crates/lander").resolve()
    env = {k: v for k, v in os.environ.items() if not k.startswith("ETNA_")}
    env.update({k: json.dumps(v) for k, v in inputs.items()})
    output = run([executable, "--ignored", "--exact", case, "--nocapture"],
                 workspace, env=env, timeout=210)
    check_runner(output.splitlines(), runner or ())
    if traces:
        for line in output.splitlines():
            if line.startswith(("ETNA ", "ETNA-SCAN ", "ETNA-TIME ")):
                print(case, line)
    histories = parse(output, workspace, row_type)
    if clock is not None:
        clock(output.splitlines(), {rows[0][:3]: rows for rows in histories if rows})
    return histories


def observe(client, executable, model=None, *, traces=False):
    if model is None:
        return index(run_fork(client, executable, "snapshot_reorg::native", Row, traces,
                              runner=NATIVE), NATIVE)
    if model.keys() != GRID:
        raise SystemExit("Missing RPC inputs")
    return index(run_fork(client, executable, "snapshot_reorg::driven", Row, traces,
                          runner=DRIVEN, ETNA_SNAPSHOT_REORG_INPUTS=sorted(DRIVEN.intersection(model))),
                 DRIVEN)


def replay(jar, client, executable, *, traces=False):
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    native = observe(client, executable, traces=traces)
    driven = observe(client, executable, model, traces=traces)
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="geth snapshot", control_batch=112,
            control_key=lambda t: t[0][:7])
