"""Follow ABCI committee updates through CometBFT voting, block execution and state reload."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from client import index, replay, stage
from restart import build_launcher, compare, stock_consensus, typed

SCENARIO = "CommitteeRotation"
MODULE = "RotationTrace"
Row = namedtuple("Row", "mode step app comet signing active queued source updates changed quorum total "
                        "calls start checkpoint pin limit")
INPUTS = {(mode, *range(44, 50)) for mode in range(1, 5)} | {
    (mode, 44, 50, *range(45, 50)) for mode in (5, 6)
}


def controls(logs):
    stay, restore, mixed, identical, live, saved = (logs[key] for key in sorted(INPUTS))
    bad = [
        changed(stay, 0, start=40),
        changed(stay, 0, checkpoint=41),
        changed(live, 1, pin=100),
        changed(saved, 2, limit=11),
        changed(stay, 0, active=3),  # Applied the first change immediately.
        changed(stay, 1, queued=3),  # Lost fallback on cold execution.
        changed(stay, 2, signing=1),  # One block early.
        changed(stay, 2, quorum=8),  # Most powerful voter alone.
        changed(stay, 3, signing=3),  # One block late.
        changed(stay, 3, quorum=2),  # Exactly two thirds.
        changed(stay, 4, changed=50),  # Empty update moved the change height.
        changed(restore, 3, queued=1),
        changed(restore, 4, signing=2),
        changed(restore, 5, signing=1),
        changed(mixed, 2, updates=4),  # Re-emitted the unchanged key.
        changed(mixed, 2, updates=2),  # Dropped the power-only change.
        changed(mixed, 4, total=3),
        changed(mixed, 4, quorum=7),
        changed(identical, 2, source=1),  # Same members, different source.
        changed(identical, 2, updates=3),
        changed(identical, 2, changed=48),
        changed(live, 1, app=45),  # A pending response did not reach the app store.
        changed(live, 1, source=1),
        changed(live, 2, calls=0),  # Missed a required replay.
        changed(saved, 1, app=44),
        changed(saved, 1, source=2),
        changed(saved, 2, calls=1),  # Replayed a committed block against the app.
    ]
    for trace in (live, saved):
        bad.extend([
            trace[:1] + trace[2:], changed(trace, 1, comet=45),
            changed(trace, 1, updates=0), changed(trace, 1, queued=1),
            changed(trace, 2, queued=3), changed(trace, 4, signing=3),
        ])
    for trace in (stay, restore, mixed, identical):
        bad.extend([
            trace[:-1], trace[:2] + trace[3:],
            changed(trace, 0, app=43), changed(trace, 1, comet=44),
            changed(trace, 2, active=3), changed(trace, 3, total=18),
        ])
    return bad


StakeRow = namedtuple("StakeRow", "mode step height matched anchor minimum queued updates")
# Step 1 matches the second landing before applying 137. Step 2 defers
# that match until after Commit. Both finish by applying 138 (step 3).
STAKE_INPUTS = {(mode, order, 3) for mode in (27, 28) for order in (1, 2)}


def stake_controls(logs):
    for (mode, order, _), trace in logs.items():
        first, second = trace
        yield trace[:-1]
        yield changed(trace, 0, matched=125 if order == 1 else 126)
        yield changed(trace, 0, anchor=126)
        yield changed(trace, 0, minimum=second.minimum)
        yield changed(trace, 0, queued=second.queued)
        yield changed(trace, 0, updates=0 if mode == 27 else 6)
        yield changed(trace, anchor=125, minimum=first.minimum, queued=first.queued, updates=0)


def verify_stake(jar, client, traces):
    model = index(tlc(jar, "StakeSwitch", module=MODULE, row_type=StakeRow), STAKE_INPUTS)

    def observe(schedules):
        rows = replay(client, "rotation::later_stake_pin", schedules)
        return index((typed(history, StakeRow) for history in rows), STAKE_INPUTS)

    independent = observe(None)
    actual = observe(model.keys())
    compare(jar, "StakeSwitch", MODULE, StakeRow, model, actual, independent,
            stake_controls, traces, peer="ABCI")


def verify(jar, client, traces):
    verify_stake(jar, client, traces)
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row), INPUTS)

    def observe(schedules):
        rows = replay(client, "rotation::replay", schedules, ignored=True)
        return index((typed(history, Row) for history in rows), INPUTS)

    independent = observe(None)
    actual = observe(model.keys())
    compare(jar, SCENARIO, MODULE, Row, model, actual, independent, controls, traces)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of both clients")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna committee rotation at {revision}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        stock_consensus(client / "tools/etna-comet", "--pin-only")
        build_launcher(client, extra=("rotation_test.go",))
        verify(jar, client, args.traces)


if __name__ == "__main__":
    main()
