"""Replay the checkpoint poll around two stock CometBFT votes over Rust ABCI."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from client import index, replay, stage
from restart import compare, stock_consensus, typed

Row = namedtuple("Row", "mode step head target ready fatal verdict prevote precommit locked disk")
# 1 samples the trusted prefix, 2 refreshes trust, 3 delivers the proposal,
# 4 delivers the prevote. The conflict fixture stops at its refresh.
SCHEDULES = {
    (mode, 1, *steps) for mode in (4, 5)
    for steps in ((2, 3, 4), (3, 2, 4), (3, 4, 2))
} | {(6, 1, 2), (6, 1, 3, 2), (6, 1, 3, 4, 2)}
INDEPENDENT = SCHEDULES - {(4, 1, 3, 2, 4)}


def controls(logs):
    match = logs[4, 1, 2, 3, 4]
    ahead = logs[5, 1, 2, 3, 4]
    late = logs[5, 1, 3, 4, 2]
    early = logs[6, 1, 2]
    between = logs[6, 1, 3, 2]
    after = logs[6, 1, 3, 4, 2]
    return [
        changed(match, 1, target=40),
        changed(match, 2, locked=1),
        changed(match, precommit=2, locked=0),
        changed(match, locked=0),
        changed(match, disk=1),
        changed(ahead, 1, ready=1),
        changed(ahead, 1, fatal=1),
        changed(ahead, 2, verdict=6),
        changed(ahead, 2, prevote=1),
        changed(ahead, precommit=0, disk=1),
        changed(ahead, locked=1),
        changed(late, 1, target=42),
        changed(late, 2, ready=0),
        changed(late, head=42),
        changed(early, prevote=2, disk=1),
        changed(between, 1, fatal=1),
        changed(between, 1, prevote=0, disk=0),
        changed(between, disk=0),
        changed(between, precommit=2, disk=2),
        changed(after, fatal=0),
        changed(after, precommit=1, locked=1),
        after[:-1],
        after[:1] + after[2:],
        between + (after[2],),
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of both clients")
    parser.add_argument("--traces", action="store_true", help="print independent client observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna checkpoint votes at {revision}", flush=True)
    model = index(tlc(jar, "Checkpoint", module="BallotTrace", row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        stock_consensus(client / "tools/etna-comet", "--build-ballot",
                        str(client / "crates/abci/etna-ballot.test"))

        def observe(inputs):
            logs = replay(client, "ballot::replay", inputs, ignored=True)
            expected = INDEPENDENT if inputs is None else SCHEDULES
            return index([typed(rows, Row) for rows in logs], expected)

        independent = observe(None)
        actual = observe(model.keys())
        compare(jar, "Checkpoint", "BallotTrace", Row, model, actual, independent, controls, args.traces)


if __name__ == "__main__":
    main()
