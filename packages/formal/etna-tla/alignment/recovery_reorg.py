"""Follow generation changes at latest and at each finalized header on the selected fork."""

import json
from collections import namedtuple
from datetime import datetime, timezone

from check import changed, tlc
from restart import compare
from snapshot_reorg import run_fork
from wait import index as by_input

MODULE = "RecoveryReorgTrace"
SCENARIO = "RecoveryRace"
GO_TEST = "recovery_rpc_test.go"
GRID = {(p, a, b) for p in (0, 2) for a in (0, 2, 9) for b in range(14)}
NATIVE = {k for k in GRID if (k[0] // 2 + k[1] + k[2]) % 2}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix old new event tip era nonce wrote fixed "
                 "depth checkpoint generation auth live start recovery initial receipt runner lookup work")


def index(histories, expected=GRID):
    indexed = by_input(histories, expected, inputs=lambda row: row[:3])
    for key, rows in indexed.items():
        if [(r.event, r.depth) for r in rows] != [(1, 0), (2, 0), (3, 1), (4, 2), (5, 3)]:
            raise SystemExit(f"Incomplete recovery history for {key}")
    return indexed


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[4:]:
                value = getattr(row, field)
                if field in ("fixed", "initial", "live", "lookup"):
                    other = value % 3 + 1
                elif field == "runner":
                    other = 3 - value
                elif field in ("tip", "checkpoint", "start"):
                    other = 2 if value == 0 else 0
                elif field == "receipt":
                    other = 2 if value == 1 else 1
                else:
                    other = value ^ 1
                yield changed(rows, i, **{field: other})


def check_times(lines, logs):
    # Parse Comet's RFC 3339 independently of the Rust formatter.
    expected = {(*key, r.event) for key, rows in logs.items() for r in rows}
    for line in lines:
        if not line.startswith("ETNA-TIME "):
            continue
        try:
            p, a, b, event, stamp, text = json.loads(line.removeprefix("ETNA-TIME "))
            key = (p, a, b, event)
            if (any(type(i) is not int for i in (*key, stamp)) or key not in expected
                    or text != datetime.fromtimestamp(stamp, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")):
                raise ValueError
            expected.remove(key)
        except (ValueError, TypeError, OSError, OverflowError) as exc:
            raise SystemExit(f"Invalid genesis timestamp observation {line}") from exc
    if expected:
        raise SystemExit(f"Missing genesis timestamps for {sorted(expected)}")


def observe(client, executable, *, traces, model=None):
    case = "snapshot_reorg::recovery_reorg::"
    if model is None:
        return index(run_fork(client, executable, case + "native", Row, traces,
                              clock=check_times), NATIVE)
    if model.keys() != GRID:
        raise SystemExit("Missing recovery fork inputs")
    return index(run_fork(client, executable, case + "driven", Row, traces,
                          clock=check_times, ETNA_RECOVERY_REORG=sorted(DRIVEN.intersection(model))),
                 DRIVEN)


def replay(jar, client, executable, *, traces=False):
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    native = observe(client, executable, traces=traces)
    driven = observe(client, executable, traces=traces, model=model)
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="geth recovery", control_batch=80,
            control_key=lambda t: t[0][:3])
    return {**native, **driven}
