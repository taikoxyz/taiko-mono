"""Compare two signed decisions after catch-up, with and without worker polls."""

from collections import namedtuple

import catch_up
import roster_wire
from check import changed, tlc
from client import replay
from restart import compare, typed
from wait import index as by_input

INPUTS = {(*prefix, schedule) for prefix in catch_up.INPUTS for schedule in range(1, 7)}
Vote = namedtuple("Vote", "profile route path schedule event height proposer applied_a applied_b "
                          "cut_a cut_b final_a final_b target_a target_b ready_a ready_b embedded miss "
                          "prevotes precommits seen_a seen_b live_b rpc_a canonical_a rpc_b canonical_b")
Row = namedtuple("Row", (*Vote._fields, *roster_wire.ACCOUNTING))


def join(stores, votes):
    # B's block at 132 embeds its own commit at 131 without A. Only the
    # first profile still has A seated. At 133 use the observed bitmap,
    # and keep its post while B is already one block ahead at 134.
    return roster_wire.delayed_rows(stores, votes, Row, 132, lambda v: (v.applied_a, v.height),
                                    initial_bitmap=int(votes[0].profile == 1))


def index(histories):
    logs = by_input(histories, INPUTS, inputs=lambda row: row[:4])
    rounds = [(h, event) for h in (133, 134) for event in range(1, 8)]
    polls = [(134, event) for event in range(8, 11)]
    for key, trace in logs.items():
        schedule = key[-1]
        expected = rounds.copy()
        if schedule == 1:
            expected.extend(polls)
        if schedule in (5, 6):
            before = 2 if schedule == 5 else 3
            expected.insert(rounds.index((134, before)), (134, 11))
        if [(r.height, r.event) for r in trace] != expected:
            raise SystemExit(f"Incomplete or reordered signed continuation for {key}")
    return logs


def controls(logs):
    bad = []
    for (profile, route, path, schedule), trace in logs.items():
        # Keep every H133 observation, but take the entire valid H134
        # suffix from the run in which the other node missed A's vote.
        if schedule in (3, 4):
            other = logs.get((profile, route, path, 4 if schedule == 3 else 3))
            if other:
                first = tuple(row for row in trace if row.height == 133)
                second = tuple(row._replace(schedule=schedule) for row in other if row.height == 134)
                bad.append(first + second)
        for i, row in enumerate(trace):
            bad.append(trace[:i] + trace[i + 1:])
            h = row.height
            # The query height stays fixed even when only B has
            # committed the successor or B's live vote set changes.
            if row.event == 6:
                bad.append(changed(trace, i, canonical_b=1-row.canonical_b))
                bad.append(changed(trace, i, rpc_a=2) if h == 133 else
                           changed(trace, i, canonical_a=1))
            if row.event == 7:
                bad.extend([changed(trace, i, rpc_a=3-row.rpc_a),
                            changed(trace, i, canonical_b=1-row.canonical_b)])
            if row.event == 11:
                bad.extend([
                    changed(trace, i, live_b=3-row.live_b), changed(trace, i, rpc_b=2),
                    changed(trace, i, embedded=2), changed(trace, i, applied_b=134),
                ])
            elif row.event == 1:
                bad.extend([changed(trace, i, final_a=h-4), changed(trace, i, prevotes=row.proposer)])
            elif row.event == 2:
                bad.extend([
                    changed(trace, i, proposer=3-row.proposer),
                    changed(trace, i, final_b=h-5 if row.final_b == h-4 else h-4),
                    changed(trace, i, embedded=3-row.embedded),
                    changed(trace, i, miss=1-row.miss),
                ])
            elif row.event == 3:
                bad.extend([changed(trace, i, final_b=h-5), changed(trace, i, prevotes=row.proposer)])
            elif row.event == 4:
                bad.append(changed(trace, i, precommits=3))
            elif row.event == 5:
                bad.extend([changed(trace, i, precommits=2), changed(trace, i, applied_b=h)])
            elif row.event == 6:
                bad.extend([
                    changed(trace, i, applied_a=h), changed(trace, i, seen_a=2),
                    changed(trace, i, seen_b=3-row.seen_b), changed(trace, i, cut_a=h-4),
                    changed(trace, i, cut_b=h-5), changed(trace, i, snap=h),
                ])
            elif row.event == 7:
                bad.extend([
                    changed(trace, i, seen_a=3-row.seen_a), changed(trace, i, full=h),
                    changed(trace, i, count_a=row.count_a+1),
                    changed(trace, i, target_a=h-4 if row.target_a == 128 else 128),
                    changed(trace, i, target_b=h-4 if row.target_b == 128 else 128),
                ])
                if h == 134 and row.miss == 1:
                    # Same current bitmap with a different parent at 133.
                    bad.append(changed(trace, i, count_a=1 if row.count_a == 4 else 4))
            else:
                bad.extend([
                    changed(trace, i, ready_a=1-row.ready_a), changed(trace, i, ready_b=0),
                    changed(trace, i, target_a=129), changed(trace, i, snap=h-1),
                    changed(trace, i, target_b=130 if row.target_b == 128 else 129),
                ])
    return bad


def verify(jar, client, stores, traces):
    module = "ProgressTrace"
    model = index(tlc(jar, "RosterProgress", module=module, row_type=Row))

    def observe(inputs):
        rows = replay(client, "roster_wire::progress", inputs, ignored=True)
        return index(join(stores, typed(history, Vote)) for history in rows)

    native = observe(None)
    driven = observe(model.keys())
    compare(jar, "RosterProgress", module, Row, model, driven, native, controls, traces,
            peer="signed continuation", control_batch=180, control_key=lambda trace: trace[0][:4])
