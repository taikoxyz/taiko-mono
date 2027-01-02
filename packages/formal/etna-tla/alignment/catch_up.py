"""Replay B's signed blocks at A in proposal-first and commit-first order."""

from collections import namedtuple

import roster_wire
from check import changed, tlc
from client import replay
from restart import compare, typed
from wait import index as by_input

INPUTS = {(profile, route, path) for profile in (1, 2, 3)
          for route in (3, 4) for path in (1, 2, 3, 4)}
Vote = namedtuple("Vote", "profile route path event height applied peer_applied parent_a embedded "
                          "miss prevote precommit checked seen_a seen_b")
Row = namedtuple("Row", (*Vote._fields, *roster_wire.ACCOUNTING))


def join(stores, votes):
    return roster_wire.delayed_rows(stores, votes, Row, 130,
                                    lambda vote: (vote.applied, vote.height))


def index(histories):
    return by_input(histories, INPUTS, inputs=lambda row: row[:3])


def controls(logs):
    bad = []
    for trace in logs.values():
        for i, row in enumerate(trace):
            bad.append(trace[:i] + trace[i + 1:])
            bad.extend([
                changed(trace, i, parent_a=3 - row.parent_a),
                changed(trace, i, peer_applied=131),
                changed(trace, i, applied=row.height if row.event != 4 else row.height - 1),
                changed(trace, i, embedded=2),
                changed(trace, i, miss=0 if row.miss else 1),
                changed(trace, i, checked=1 - row.checked),
                changed(trace, i, seen_b=2),
            ])
            if row.event in (2, 3):
                bad.append(changed(trace, i, snap=row.height))
            if row.event == 3:
                bad.append(changed(trace, i, precommit=2 if row.precommit == 3 else 3))
                bad.append(changed(trace, i, prevote=2 - row.prevote))
            if row.event == 4:
                bad.extend([
                    changed(trace, i, seen_a=3 - row.seen_a),
                    changed(trace, i, full=row.height),
                    changed(trace, i, count_a=row.count_a + 1),
                    changed(trace, i, count_c=1),
                ])
                if row.profile == 2:
                    bad.append(changed(trace, i, word_a=257, paid=0, eff=10**9))
        # Copy the correct final state onto the intermediate commit.
        first = next(i for i, row in enumerate(trace) if row.event == 4)
        bad.append(changed(trace, first, snap=132, count_a=trace[-1].count_a))
    return bad


def verify(jar, client, stores, traces):
    module = "CatchUpTrace"
    model = index(tlc(jar, "RosterWait", module=module, row_type=Row))

    def observe(inputs):
        rows = replay(client, "roster_wire::catch_up", inputs, ignored=True)
        return index(join(stores, typed(history, Vote)) for history in rows)

    native = observe(None)
    driven = observe(model.keys())
    compare(jar, "RosterWait", module, Row, model, driven, native, controls, traces,
            peer="catch-up", control_batch=400)
