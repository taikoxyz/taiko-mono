"""Follow a G1 decision across interrupted writes, the handshake and its successor."""

from collections import namedtuple
from itertools import product

import recovery_rollover as rollover
from check import tlc
from client import replay
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryStoreTrace"
SCENARIO = "RecoveryStore"
Row = namedtuple("Row", "mode target stop sibling advance step block comet response info replay finals commits ack "
                        "signers next last_vote seen confirmed proposer pv pc "
                        "disk local pending el checkpoint floor trust after "
                        "tip latest finalized polls accepted known safe settled")
GRID = set(product(range(5), (1, 2, 4), range(7), (0,), (0,)))
# Only an observer can lag without withholding voting power on these paths.
GRID.update((m, peer, 0, sibling, advance) for m, peer in ((1, 1), (2, 2), (3, 1), (4, 1))
            for sibling in (1, 2) for advance in range(4))


def index(histories):
    logs = index_inputs(histories, GRID, inputs=lambda row: row[:5])
    for key, rows in logs.items():
        if tuple(r.step for r in rows) != (0, 1, 2, 3):
            raise SystemExit(f"Incomplete store history for {key}")
    return logs


def observe(client, old, parents, model=None):
    if model is not None and model.keys() != GRID:
        raise SystemExit("Missing store inputs")
    cases = None if model is None else set(model)
    records = replay(client, "restart::recovery_quorum::store", cases, ignored=True)
    return index(rollover.joined(records, old, parents, Row))


def check_view(row):
    key = row[:5]
    # The worker can learn 128 before replay, or still attest to 126
    # while replay uses the decided block's own anchor at 127.
    if row.step == 3:
        view = (0, 128, 2, 128, 128)
    elif not row.sibling:
        view = (0, 127, 1, 127, 127)
    elif row.step == 0 or (row.step == 1 and row.advance < 2):
        view = (row.sibling, 126 if row.sibling == 1 else 127, 0, 126, 126)
    elif row.advance < 2:
        view = (0, 127 + row.advance, 1 + row.advance, 126, 126)
    else:
        view = (0, 128, 2, 128, 0 if row.advance == 3 else 128)
    waits = 2 if row.sibling and row.step == 2 and row.advance < 2 else 0
    accepted = row.step == 3 or (row.step == 0 and not row.sibling)
    if ((row.tip, row.latest, row.finalized, row.known, row.trust) != view
            or (row.polls, row.accepted) != (waits, accepted)):
        raise SystemExit(f"Wrong L1 view or trust at {key}, step {row.step}")
    # Only a real FinalizeBlock writes forkchoice. A missing record
    # suppresses the safe hash even when the decided anchor is final.
    safe = row.block if row.finals and row.trust else 0
    settled = row.block - 4 if row.finals else 0
    if (row.safe, row.settled) != (safe, settled):
        raise SystemExit(f"Wrong execution forkchoice at {key}, step {row.step}")


def check_join(logs, parents):
    # Join the new FilePV observations to the last actual vote by this
    # key. A removed validator must keep that vote across both heights.
    for key, (cut, boot, replayed, child) in logs.items():
        mode, bit, stop, sibling, advance = key
        prefix = parents[mode]
        end = prefix[-1]
        keys = end.seen
        last = max(r.height for r in prefix if r.seen & bit)
        if (end.height, end.checkpoint, end.floor) != (130, 126, 126):
            raise SystemExit(f"Wrong G1 parent at {key}")
        if (sibling and (keys & bit or stop)) or (advance and not sibling):
            raise SystemExit(f"Invalid lagging observer at {key}")
        for row in (cut, boot, replayed, child):
            if ((row.signers, row.next, row.after) != (end.saved, end.future, end.after)
                    or (row.seen, row.confirmed) != (keys, keys)
                    or row.last_vote != (row.block if keys & bit else last)):
                raise SystemExit(f"Vote history changed at {key}, step {row.step}")
            check_view(row)
            if row.info != row.local or row.checkpoint != row.disk - 4 or row.floor > row.checkpoint:
                raise SystemExit(f"Wrong store observation at {key}, step {row.step}")
        for row in (cut, child):
            if (row.proposer not in (1, 2, 4) or row.proposer & keys == 0
                    or (row.pv, row.pc) != (keys, keys)):
                raise SystemExit(f"Missing live votes at {key}")
        if ((cut.replay, cut.finals, cut.commits, cut.ack, cut.response, cut.comet) !=
                (0, stop >= 1, stop >= 4, stop >= 5, 130 + (stop >= 2), 130 + (stop == 6))
                or (cut.el, cut.pending, cut.disk, cut.local, cut.floor) !=
                (130 + cut.finals, 131 if 1 <= stop <= 3 else 0,
                 130 + (stop >= 3), 130 + cut.commits, 126 + cut.commits)):
            raise SystemExit(f"Wrong interruption at {key}")
        if ((boot.block, boot.comet, boot.response, boot.local, boot.disk, boot.pending, boot.el, boot.floor)
                != (131, cut.comet, cut.response, cut.disk, cut.disk, 0, cut.el, cut.floor)
                or cut.block != boot.block):
            raise SystemExit(f"Reloaded a different image at {key}")
        real = 131 - boot.info
        if ((replayed.replay, replayed.finals, replayed.commits, replayed.ack)
                != (131 - boot.comet, real, real, real)
                or any((boot.replay, boot.finals, boot.commits, boot.ack))
                or any(row.proposer or row.pv or row.pc for row in (boot, replayed))):
            raise SystemExit(f"Wrong handshake path at {key}")
        for row, h in ((replayed, 131), (child, 132)):
            # A committed image missing only the prune needs no new ABCI
            # Commit during replay. The next raised floor cleans it up.
            low = boot.floor if h == 131 and not real else h - 4
            if ((row.block, row.comet, row.response, row.disk, row.local, row.el, row.pending, row.floor)
                    != (h, h, h, h, h, h, 0, low)):
                raise SystemExit(f"Incomplete recovery at {key}, height {h}")
        if child.confirmed != replayed.seen or (child.replay, child.finals, child.commits, child.ack) != (0, 1, 1, 1):
            raise SystemExit(f"Wrong successor at {key}")


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[5:]:
                altered = row._replace(**{field: getattr(row, field) ^ 1})
                yield rows[:i] + (altered,) + rows[i+1:]


def main():
    jar, revision, traces = rollover.options(__doc__)
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    old, parents = rollover.before_landing(jar)
    check_join(model, parents)
    with rollover.runner(revision, successor=True) as client:
        native = observe(client, old, parents)
        check_join(native, parents)
        driven = observe(client, old, parents, model)
        check_join(driven, parents)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="Forge + three ABCI apps + CometBFT", control_batch=272,
            control_key=lambda rows: rows[0][:5])


if __name__ == "__main__":
    main()
