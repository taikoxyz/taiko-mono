"""Compare local L1 finality at the first post-recovery settlement boundary."""

from collections import namedtuple
from itertools import product

import recovery_fresh as fresh
import recovery_rollover as rollover
from check import changed, tlc
from client import replay
from restart import compare, typed
from wait import index as index_inputs

MODULE = "RecoveryFinalityTrace"
SCENARIO = "RecoveryFinality"
Row = namedtuple("Row", "mode early poll round signers proposer full prevotes nil_pv precommits nil_pc "
                        "locked applied seen confirmed saved future view matched prepared accepted lag "
                        "empty hot cold waited ahead committed trusted checkpoint floor after")
GRID = set(product(range(5), range(8), range(2)))


def index(histories):
    logs = index_inputs(histories, GRID, inputs=lambda row: row[:3])
    for key, rows in logs.items():
        if (tuple(r.round for r in rows) not in ((0,), (0, 1))
                or rows[-1].applied != 7 or any(r.applied for r in rows[:-1])):
            raise SystemExit(f"Incomplete round history for {key}")
    return logs


def prefixes(jar):
    # Old branch 1 has B and C at 129 while A only prevoted in round two.
    # Take four heights before the unsigned probe in the original projection.
    old = rollover.prefixes(jar)
    histories = rollover.index(tlc(jar, rollover.SCENARIO, module=rollover.MODULE, row_type=rollover.Row))
    rollover.check_join(histories, old)
    return old[0, 1], {m: histories[0, 1, m, 0][:-1] for m in range(5)}


def observe(client, old, parents, model=None):
    if model is not None and model.keys() != GRID:
        raise SystemExit("Missing finality inputs")
    cases = None if model is None else set(model)
    logs = []
    for before, prefix, actual in replay(client, "restart::recovery_quorum::finality", cases, ignored=True):
        rows = typed(actual, Row)
        mode = rows[0].mode
        if typed(before, fresh.Row) != old or typed(prefix, rollover.Row) != parents.get(mode):
            raise SystemExit(f"Different G0 or G1 prefix for {rows[0][:3]}")
        logs.append(rows)
    return index(logs)


def check_join(logs, parents):
    for key, rows in logs.items():
        mode, early, poll = key
        end = parents[mode][-1]
        # This fixture has no further change of voting power from 130 to
        # 133. Each positive-power key is necessary to exceed two thirds.
        voters = end.seen
        power = end.saved
        if ((end.height, end.checkpoint, end.floor, end.future, end.after) != (130, 126, 126, power, power)
                or voters != {21: 7, 36: 6, 33: 5}.get(power)):
            raise SystemExit(f"Inconsistent parent at {key}")
        for i, r in enumerate(rows):
            mask = early if i == 0 else early | voters
            full = bool(r.proposer & mask)
            yes = mask if full else 0
            votes = yes & voters
            decision = votes == voters
            late = 7 - mask if decision else 0
            all_done = 7 if decision else 0
            matched = mask if poll else 0
            if (r.signers, r.saved, r.future, r.after) != (power,) * 4:
                raise SystemExit(f"Wrong successor roster at {key}")
            if (r.proposer not in (1, 2, 4) or not r.proposer & voters or
                    (r.view, r.matched, r.prepared, r.full, r.accepted, r.lag, r.empty) !=
                    (mask, matched, r.proposer, full, yes, 7 - mask if full else 0, 0 if full else 7)):
                raise SystemExit(f"Wrong local L1 observations at {key}, round {i}")
            if ((r.prevotes, r.nil_pv, r.precommits, r.nil_pc, r.locked) !=
                    (votes, voters - votes, voters if decision else 0, 0 if decision else voters, all_done)
                    or decision != (i == len(rows) - 1)):
                raise SystemExit(f"Wrong votes or termination at {key}, round {i}")
            if ((r.hot, r.cold, r.waited, r.ahead) !=
                    (mask if decision else 0, late, late, mask if late else 0)):
                raise SystemExit(f"Wrong FinalizeBlock path at {key}, round {i}")
            if ((r.applied, r.committed, r.seen, r.confirmed, r.trusted, r.checkpoint, r.floor) !=
                    (all_done, all_done, voters if decision else 0, end.seen if decision else 0,
                     7 if decision else matched, 126 + decision, 126 + decision)):
                raise SystemExit(f"Wrong commit or trust boundary at {key}, round {i}")


def controls(logs):
    for rows in logs.values():
        if len(rows) == 2:
            yield rows[:-1]
        for i, row in enumerate(rows):
            for field in Row._fields[3:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})


def main():
    jar, revision, traces = rollover.options(__doc__)
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    old, parents = prefixes(jar)
    check_join(model, parents)
    with rollover.runner(revision) as client:
        native = observe(client, old, parents)
        check_join(native, parents)
        driven = observe(client, old, parents, model)
        check_join(driven, parents)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="Forge + three ABCI apps + CometBFT", control_batch=420,
            control_key=lambda rows: rows[0][:3])


if __name__ == "__main__":
    main()
