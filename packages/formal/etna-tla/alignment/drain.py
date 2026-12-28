"""Compare queue delivery orders after the first delayed prevote."""

from collections import namedtuple
from itertools import permutations

from check import changed, tlc
from restart import compare

Row = namedtuple("Row", "power action round phase prevotes signed commits waiting locked applied")
INPUTS = {(b, *delivery, *commits) for b in (2, 3)
          for delivery in permutations((1, 2, 3)) for commits in ((5, 6), (6, 5))}


def index(histories, expected):
    logs = {}
    for trace in histories:
        if (not trace or trace[0].action != 0
                or any(row.power != trace[0].power or row.action not in range(1, 8)
                       for row in trace[1:])):
            raise SystemExit(f"Inconsistent delivery trace {trace}")
        # Which wait fires is an output. Send only the two delivery orders.
        key = (trace[0].power, *(row.action for row in trace if row.action in (1, 2, 3, 5, 6)))
        if key in logs:
            raise SystemExit(f"Duplicate delivery order {key}")
        logs[key] = trace
    if logs.keys() != expected:
        raise SystemExit(f"Missing orders {expected - logs.keys()}, extra {logs.keys() - expected}")
    return logs


def controls(logs):
    bad = []
    for trace in logs.values():
        first = next(i for i, row in enumerate(trace) if row.action in (2, 3))
        commits = next(i for i, row in enumerate(trace) if row.action in (5, 6))
        bad.extend([
            changed(trace, first, signed=1 - trace[first].signed),
            changed(trace, first, prevotes=3),
            changed(trace, 3, phase=6 if trace[3].phase == 5 else 5),
            changed(trace, commits, commits=3),
            changed(trace, commits, waiting=1 - trace[commits].waiting),
            changed(trace, -2, waiting=0),
            changed(trace, -2, round=1),
            changed(trace, -2, locked=1),
            changed(trace, round=0),
            changed(trace, applied=42),
            trace[:-1],
        ])
        if trace[4].action == 4:
            bad.append(trace[:4] + trace[5:])
        else:
            bad.append(trace[:4] + (trace[3]._replace(action=4),) + trace[4:])
    return bad


def verify(jar, observe, traces):
    model = index(tlc(jar, "ProposalWait", module="DrainTrace", row_type=Row), INPUTS)
    native = index(observe(None), INPUTS)
    driven = index(observe(model.keys()), INPUTS)
    compare(jar, "ProposalWait", "DrainTrace", Row, model, driven, native, controls, traces,
            peer="CometBFT queues")
