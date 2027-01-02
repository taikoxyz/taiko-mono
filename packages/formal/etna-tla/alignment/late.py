"""Compare decisions made while the first proposer is still waiting."""

from collections import namedtuple

from check import changed, tlc
from restart import compare
from wait import index as by_input

Row = namedtuple("Row", "power route event first peer_y peer_applied round checked_y applied selected")
# On route 2 A inspects Y before B applies it. On routes 3 and 4 B
# applies Y while A waits. A then gets the commit or proposal first.
INPUTS = {(2, 2), (3, 2), (3, 3), (3, 4)}


def index(histories, expected):
    return by_input(histories, expected, inputs=lambda row: (row.power, row.route))


def controls(logs):
    bad = []
    for (_, route), trace in logs.items():
        for i, row in enumerate(trace):
            bad.append(trace[:i] + trace[i + 1:])
            for field in ("first", "peer_y", "round", "checked_y"):
                bad.append(changed(trace, i, **{field: 1 - getattr(row, field)}))
            for field in ("peer_applied", "applied"):
                other = 42 if getattr(row, field) == 41 else 41
                bad.append(changed(trace, i, **{field: other}))
            bad.append(changed(trace, i, selected=1))
        # Keep the final block but change the entire path to it.
        if route in (3, 4):
            bad.append(tuple(row._replace(power=2) for row in trace))
            bad.append(tuple(row._replace(route=4 if route == 3 else 3) for row in trace))
        if route != 3:
            bad.append(tuple(row._replace(checked_y=0) for row in trace))
    return bad


def verify(jar, observe, traces, *, peer="CometBFT pair"):
    model = index(tlc(jar, "ProposalWait", module="LateTrace", row_type=Row), INPUTS)
    native = index(observe(None), INPUTS)
    driven = index(observe(model.keys()), INPUTS)
    compare(jar, "ProposalWait", "LateTrace", Row, model, driven, native, controls, traces,
            peer=peer)
