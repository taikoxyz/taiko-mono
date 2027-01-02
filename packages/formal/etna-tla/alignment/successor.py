"""Follow a saved commit into the next proposer's actual LastCommit."""

from collections import namedtuple

from check import changed, tlc
from restart import compare
from wait import index as by_input


Row = namedtuple("Row", "power route delivery event saved_a saved_b local_b embedded miss "
                 "prevotes precommits b_applied a_applied")
# With B at exactly two thirds A's vote was already necessary at 42.
INPUTS = {(2, 2, 0)} | {(3, r, d) for r in (2, 3, 4) for d in (0, 1, 2)}


def index(histories, expected):
    return by_input(histories, expected, inputs=lambda row: (row.power, row.route, row.delivery))


def controls(logs):
    bad = []
    for (_, _, delivery), trace in logs.items():
        for i, row in enumerate(trace):
            bad.append(trace[:i] + trace[i + 1:])
            for field in ("saved_a", "saved_b", "local_b", "embedded"):
                other = 1 if getattr(row, field) == 2 else 2
                bad.append(changed(trace, i, **{field: other}))
            for field in ("prevotes", "precommits"):
                bad.append(changed(trace, i, **{field: getattr(row, field) ^ 1}))
            for field in ("a_applied", "b_applied"):
                other = 43 if getattr(row, field) == 42 else 42
                bad.append(changed(trace, i, **{field: other}))
            if row.embedded:
                bad.append(changed(trace, i, miss=1 - row.miss))
        if delivery:
            bad.append(tuple(row._replace(delivery=3 - delivery) for row in trace))
        if trace[-1].embedded == 3:
            # A nil signature and no signature give the same bitmap.
            for field in ("local_b", "embedded"):
                bad.append(tuple(row._replace(**{field: 1}) if getattr(row, field) == 3 else row
                                 for row in trace))
        # Consistent flags and bitmap, but for the wrong set of votes.
        bad.append(tuple(row._replace(embedded=1 if row.embedded == 2 else 2, miss=1 - row.miss)
                         if row.embedded else row for row in trace))
    return bad


def verify(jar, observe, traces):
    model = index(tlc(jar, "ProposalWait", module="SuccessorTrace", row_type=Row), INPUTS)
    native = index(observe(None), INPUTS)
    driven = index(observe(model.keys()), INPUTS)
    compare(jar, "ProposalWait", "SuccessorTrace", Row, model, driven, native, controls, traces,
            peer="ABCI successor")
    return driven, native
