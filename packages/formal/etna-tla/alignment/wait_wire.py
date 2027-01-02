"""Compare one- and two-validator consensus with real Rust applications over ABCI."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import ahead
import catch_up
import late
import last_commit_bond
import limit
import progress
import roster_wire
import successor
from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import build_launcher, compare, stock_consensus, typed
from wait import index as index_inputs

Row = namedtuple("Row", "mode event result app pending anchor signed saved response comet")
INPUTS = {
    "ProposalWait": {(i,) for i in range(1, 6)},
    "FinalizeHandover": {(6,)},
    "ConsensusLifecycle": {(7,)},
}


def index(histories, expected):
    return index_inputs(histories, expected, inputs=lambda row: (row.mode,))


def controls(logs):
    bad = []
    for trace in logs.values():
        for i, row in enumerate(trace):
            bad.extend([
                trace[:i] + trace[i + 1:],
                changed(trace, i, app=42 if row.app == 41 else 41),
                changed(trace, i, comet=42 if row.comet == 41 else 41),
                changed(trace, i, pending=0 if row.pending else 1),
                changed(trace, i, anchor=101 if row.anchor == 100 else 100),
                changed(trace, i, signed=2 if row.signed == 1 else 1),
                changed(trace, i, saved=1 - row.saved),
                changed(trace, i, response=1 - row.response),
            ])
            if row.event == 2:
                bad.append(changed(trace, i, result=3 - row.result))
            if row.event == 3 and row.signed == 2:
                # A nil vote from the sole voter cannot deliver X.
                bad.append(trace + (Row(row.mode, 5, 1, 41, 1, 100, 3, 1, 0, 41),))
    return bad


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of both clients")
    parser.add_argument("--traces", action="store_true", help="print independent socket observations")
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--staking", action="store_true",
                       help="replay the successor bitmaps and use Forge committees over ABCI")
    scope.add_argument("--signed-only", action="store_true",
                       help="only compare the signed continuation at 133 and 134 with Forge committees")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        stock = stock_consensus(client / "tools/etna-comet", "--build-wire",
                                str(client / "crates/abci/etna-wire.test"))
        print(f"Etna ABCI at {revision} with {stock['module']}", flush=True)
        if args.staking or args.signed_only:
            build_launcher(client, extra=("progress_gate_test.go",))
        if args.signed_only:
            progress.verify(jar, client, roster_wire.stage_stores(revision, client), args.traces)
            return

        models = {name: index(tlc(jar, name, module="WaitWireTrace", row_type=Row), keys)
                  for name, keys in INPUTS.items()}
        schedules = set().union(*models.values())

        def observe(inputs):
            logs = replay(client, "wait_wire::replay", inputs, ignored=True)
            return index([typed(rows, Row) for rows in logs], schedules)

        native = observe(None)
        driven = observe(schedules)
        for name, model in models.items():
            compare(jar, name, "WaitWireTrace", Row, model,
                    {k: driven[k] for k in model}, {k: native[k] for k in model},
                    controls, args.traces, peer="socket")

        def pair(inputs):
            logs = replay(client, "late_wire::replay", inputs, ignored=True)
            return [typed(rows, late.Row) for rows in logs]

        late.verify(jar, pair, args.traces, peer="ABCI socket pair")

        def follow(inputs):
            logs = replay(client, "successor::replay", inputs, ignored=True)
            return [typed(rows, successor.Row) for rows in logs]

        children = successor.verify(jar, follow, args.traces)
        if args.staking:
            stores = roster_wire.verify(jar, revision, client, args.traces)
            ahead.verify(jar, client, stores, args.traces)
            catch_up.verify(jar, client, stores, args.traces)
            limit.verify(jar, client, args.traces)
            progress.verify(jar, client, stores, args.traces)
    if args.staking:
        last_commit_bond.verify(jar, revision, *children, args.traces)


if __name__ == "__main__":
    main()
