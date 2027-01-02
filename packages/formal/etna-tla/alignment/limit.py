"""Compare unsigned height-133 probes across two finalized L1 views."""

from collections import namedtuple

import catch_up
from check import changed, tlc
from client import replay
from restart import compare, typed
from wait import index as by_input

INPUTS = {(*inputs, order) for inputs in catch_up.INPUTS for order in (1, 2)}
Row = namedtuple("Row", "profile route path order event height_a height_b checkpoint included "
                        "final_a final_b matched_a matched_b prepared verdict_a verdict_b embedded miss")


def index(histories):
    return by_input(histories, INPUTS, inputs=lambda row: row[:4])


def controls(logs):
    bad = []
    for trace in logs.values():
        for i, row in enumerate(trace):
            bad.append(trace[:i] + trace[i + 1:])
            for field in ("height_a", "height_b"):
                bad.append(changed(trace, i, **{field: 133}))
            for field in ("checkpoint", "included", "final_a", "final_b", "matched_a", "matched_b"):
                value = 129 if getattr(row, field) == 128 else 128
                bad.append(changed(trace, i, **{field: value}))
            for field in ("verdict_a", "verdict_b", "embedded"):
                bad.append(changed(trace, i, **{field: 3 - getattr(row, field)}))
            bad.append(changed(trace, i, prepared=1 - row.prepared))
            bad.append(changed(trace, i, miss=0 if row.miss else 1))
    return bad


def verify(jar, client, traces):
    module = "LimitTrace"
    model = index(tlc(jar, "RosterLimit", module=module, row_type=Row))

    def observe(inputs):
        logs = replay(client, "roster_wire::limit", inputs, ignored=True)
        return index(typed(rows, Row) for rows in logs)

    native = observe(None)
    driven = observe(model.keys())
    compare(jar, "RosterLimit", module, Row, model, driven, native, controls, traces,
            peer="unsigned proposal", control_batch=400)
