"""Follow B's commits while A's first ProcessProposal is still pending."""

from collections import namedtuple

import roster_wire
from check import changed, tlc
from client import replay
from restart import compare, typed
from wait import index as by_input

INPUTS = {(profile, route, ahead) for profile in (1, 2, 3)
          for route in (3, 4) for ahead in (1, 2)}
Vote = namedtuple("Vote", "profile route ahead event first peer_y peer_applied round checked_y "
                          "applied selected child embedded miss prevotes precommits seen_b b_power")
Row = namedtuple("Row", (*Vote._fields, *roster_wire.ACCOUNTING))


def join(stores, votes):
    return roster_wire.delayed_rows(stores, votes, Row, 129,
                                    lambda vote: (vote.peer_applied, vote.child))


def index(histories):
    return by_input(histories, INPUTS, inputs=lambda row: row[:3])


def controls(logs):
    bad = []
    for trace in logs.values():
        for i, row in enumerate(trace):
            bad.append(trace[:i] + trace[i + 1:])
            if row.event not in (8, 9, 10):
                continue
            bad.extend([
                changed(trace, i, first=1),
                changed(trace, i, applied=130),
                changed(trace, i, peer_applied=row.child if row.event != 10 else row.child - 1),
                changed(trace, i, child=132 if row.child == 131 else 131),
                changed(trace, i, embedded=2),
                changed(trace, i, miss=0 if row.miss else 1),
                changed(trace, i, prevotes=3),
                changed(trace, i, precommits=row.precommits ^ 2),
                changed(trace, i, seen_b=2),
                changed(trace, i, b_power=2),
                changed(trace, i, snap=row.child if row.event != 10 else row.child - 1),
                changed(trace, i, full=row.child),
                changed(trace, i, units=3),
                changed(trace, i, count_a=row.count_a + 1),
                changed(trace, i, count_b=1),
                changed(trace, i, count_c=1),
            ])
            if row.event == 10:
                # Report the right height with the prior accounting.
                prior = trace[i - 1]
                if (row.count_a, row.eff) != (prior.count_a, prior.eff):
                    bad.append(changed(trace, i, word_a=prior.word_a, eff=prior.eff,
                                       paid=prior.paid, count_a=prior.count_a))
                if row.profile == 3:
                    bad.append(changed(trace, i, word_a=1, word_c=0, exit_height=0))
        bad.extend([changed(trace, -1, applied=trace[-1].peer_applied),
                    changed(trace, -1, selected=1),
                    changed(trace, -2, checked_y=1 - trace[-2].checked_y)])
    return bad


def verify(jar, client, stores, traces):
    module = "AheadTrace"
    model = index(tlc(jar, "RosterWait", module=module, row_type=Row))

    def observe(inputs):
        rows = replay(client, "roster_wire::ahead", inputs, ignored=True)
        return index(join(stores, typed(history, Vote)) for history in rows)

    native = observe(None)
    driven = observe(model.keys())
    compare(jar, "RosterWait", module, Row, model, driven, native, controls, traces,
            peer="waiting proposer", control_batch=240)
