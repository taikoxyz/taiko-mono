"""Follow EtnaStaking stores through Rust committee selection and CometBFT voting."""

import argparse
import json
import os
import re
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, protocol, run, tlc
from client import index, replay, stage
from restart import build_launcher, compare, stock_consensus, typed
import rotation

SCENARIO = "SnapshotBoundary"
MODULE = "RotationTrace"
Sets = namedtuple("Sets", "mode step success snapshot full total signing following queued updates")
Row = namedtuple("Row", "mode step success full height stake records source queued updates")
Vote = namedtuple("Vote", (*rotation.Row._fields, "included", "final", "matched", "peer", "blocked"))
MODES = range(7, 11)
HEIGHTS = range(127, 139)
RAW_HEIGHTS = range(125, HEIGHTS.stop)
WORDS = 2 + 2 * 128
INPUTS = {(mode, *HEIGHTS) for mode in MODES}
# Observe inclusion, finality and trust separately at both full suffixes.
# 59 marks a reopened app, before the handshake at either 128 or 137.
PREFIX = (*range(45, 54), 56, 57, 58)
SUFFIX = (54, 60, 61, 62, 55)
VOTES = {(mode, 44, *PREFIX, *SUFFIX) for mode in MODES}
EARLY = {(mode, 44, 59, *PREFIX, *SUFFIX) for mode in range(11, 19)}
LATE = {(mode, 44, *PREFIX, 59, *SUFFIX) for mode in range(19, 27)}
CUTS = EARLY | LATE


def observations(results, modes=MODES, heights=RAW_HEIGHTS, prefix="snapshot", *, label="SNAP"):
    cases = []
    for mode in modes:
        test = results[f"test_{prefix}{mode}()"]
        if test["status"] != "Success":
            raise SystemExit(f"Snapshot mode {mode} did not pass")
        rows = []
        for line in test["decoded_logs"]:
            if not line.startswith(label + " "):
                continue
            _, case, step, success, full, base, data = line.split()
            if (int(case) != mode or int(step) != heights.start + len(rows) or success not in ("0", "1")
                    or not re.fullmatch(r"0x[0-9a-fA-F]{64}", base)
                    or not re.fullmatch(rf"0x[0-9a-fA-F]{{{WORDS * 64}}}", data)):
                raise SystemExit(f"Malformed snapshot in mode {mode}, row {len(rows)}")
            rows.append((mode, int(step), int(success), int(full), base, data))
        if len(rows) != len(heights):
            raise SystemExit(f"Incomplete snapshot history in mode {mode}")
        cases.append(rows)
    return cases


def signing_sets(client, results, modes, heights, prefix):
    # Hand Rust the raw snapshot words from this run. It computes the
    # H+2 set without the model's expected members or validator updates.
    cases = observations(results, modes, heights, prefix)
    (client / "crates/abci/snapshots.json").write_text(json.dumps(cases))
    actual = replay(client, f"snapshot::{prefix}", None, ignored=True)
    expected = {(mode, *heights) for mode in modes}
    return index((typed(history, Sets) for history in actual), expected)


def merge_signing_sets(bonds, decisions, row_type, block_success):
    """Pair each bond observation with the decision from that block's snapshot."""
    if len(bonds) != len(decisions):
        raise SystemExit("Expected one signing decision per staking call")
    rows = []
    for b, d in zip(bonds, decisions):
        if (b.mode, b.step, block_success(b), b.snapshot, b.full, b.total) != d[:6]:
            raise SystemExit(f"Snapshot mismatch {b} vs {d}")
        rows.append(row_type(*b, *d[-4:]))
    return tuple(rows)


def actions(model):
    # Pass only the block-start outcomes. The contract owns all writes.
    return ",".join(str(x) for key in sorted(model) for row in model[key]
                    for x in (row.mode, row.step, row.success))


def forge(work, model=None):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if model is None:
        env.pop("ETNA_SNAPSHOT_STEPS", None)
    else:
        env["ETNA_SNAPSHOT_STEPS"] = actions(model)
    output = run(["forge", "test", "--offline", "-vv", "--json", "--match-contract",
                  "^SnapshotTraceTest$"], work, env=env)
    suite = json.loads(output)["alignment/SnapshotTrace.t.sol:SnapshotTraceTest"]
    return observations(suite["test_results"])


def controls(logs):
    timely, retry, twice, stale = (logs[key] for key in sorted(INPUTS))
    bad = [
        changed(timely, 1, stake=18),  # Included the registration in the same block.
        changed(timely, 2, full=129),
        changed(timely, 2, records=3),
        changed(timely, 2, source=2),
        changed(retry, 1, full=128),
        changed(retry, 1, height=128),
        changed(retry, 1, queued=2),  # Reused a stale snapshot that passes the stake test.
        changed(retry, 2, records=5),
        changed(retry, 2, stake=10),
        changed(retry, 2, updates=0),
        changed(twice, 2, height=129),
        changed(twice, 3, queued=1),
        changed(stale, 3, height=130),
        changed(stale, 3, queued=3),
        changed(stale, 4, full=131),  # An ordinary retry needs only the height write.
        changed(stale, 4, source=1),
    ]
    for trace in logs.values():
        bad.extend([trace[:-1], trace[:1] + trace[2:], changed(trace, 0, records=5),
                    changed(trace, 1, success=1 - trace[1].success), changed(trace, 5, updates=1)])
    return bad


def vote_controls(logs):
    bad = []
    for key, trace in logs.items():
        # Key by event instead of position. The two cuts occur at different
        # heights and shift the following observations by one row.
        at = {row.step: i for i, row in enumerate(trace)}
        if key in CUTS:
            cut = at[59]
            previous, saved, resumed = trace[cut - 1:cut + 2]
            bad.extend([
                trace[:cut] + trace[cut + 1:],
                changed(trace, cut, app=resumed.app if saved.app == previous.app else previous.app),
                changed(trace, cut, comet=resumed.comet),
                changed(trace, cut, updates=0 if saved.updates else 1),
                changed(trace, cut, included=saved.included ^ 1),
                changed(trace, cut, final=saved.final ^ 1),
                changed(trace, cut, matched=saved.matched ^ 1),
                changed(trace, cut + 1, calls=1 - resumed.calls),
            ])
            if key in LATE:
                bad.extend([
                    changed(trace, cut, checkpoint=42 if saved.checkpoint == 41 else 41),
                    changed(trace, cut, pin=103 if saved.pin == 101 else 101),
                    changed(trace, at[60], calls=1),
                ])
        bad.extend([
            trace[:-1],
            changed(trace, 0, start=39),
            changed(trace, 0, checkpoint=40),
            changed(trace, 1, pin=100),
            changed(trace, -1, limit=11),
            changed(trace, at[45], queued=2),
            changed(trace, at[46], signing=1),
            changed(trace, at[47], quorum=2),
            changed(trace, at[47], signing=2),
            changed(trace, at[50], signing=3 if (key[0] - 7) % 4 == 0 else 1),
            changed(trace, at[53], app=52),
            changed(trace, at[55], blocked=0),    # Tried to release two heights.
            changed(trace, at[55], signing=1 if trace[-1].signing == 3 else 3),
        ])
        for first, height, checkpoint, old_pin in ((56, 54, 42, 101), (60, 55, 43, 103)):
            i = at[first]
            bad.extend([
                changed(trace, at[height - 1], blocked=0),
                changed(trace, i, blocked=0),            # Inclusion alone allowed a proposal.
                changed(trace, i, final=checkpoint),
                changed(trace, i, peer=1),
                changed(trace, i + 1, peer=2),           # Required a poll to judge a witness.
                changed(trace, i + 1, matched=checkpoint),
                changed(trace, i + 2, checkpoint=checkpoint),
                changed(trace, at[height], checkpoint=checkpoint - 1),
                changed(trace, at[height], pin=old_pin),
                trace[:i] + trace[i + 3:],              # Omitted the L1 observations.
            ])
    return bad


def check_recovery(logs):
    # Drop only the interruption and its replay count. Every other field
    # must be identical to the uninterrupted history for this contract run.
    for key in sorted(CUTS):
        mode = key[0]
        steady = 7 + (mode - 7) % 4
        live = 11 <= mode <= 14 or 19 <= mode <= 22
        trace = logs[key]
        i = key[1:].index(59)
        previous, cut, resumed = trace[i - 1:i + 2]
        # Comet still holds its old sets. The saved response and commit
        # already exist in both cases. Only the durable app prefix differs.
        app = previous if live else resumed
        expected = previous._replace(
            step=59, app=app.app, checkpoint=app.checkpoint, pin=app.pin, source=app.source,
            updates=resumed.updates, quorum=resumed.quorum, total=resumed.total,
        )
        if cut != expected or resumed.calls != int(live):
            raise SystemExit(f"Incorrect Commit interruption or replay in mode {mode}")
        rows = (*trace[:i], resumed._replace(calls=0), *trace[i + 2:])
        if tuple(row._replace(mode=steady) for row in rows) != logs[(steady, 44, *PREFIX, *SUFFIX)]:
            raise SystemExit(f"Interrupted snapshot diverged from mode {steady} in mode {mode}")


def vote_histories(client, schedules):
    def observe(test):
        rows = replay(client, test, schedules, ignored=True)
        return index((typed(history, Vote) for history in rows), VOTES | CUTS)

    cold = observe("rotation::boundary")
    proposed = observe("rotation::proposed")
    check_recovery(cold)
    for key in sorted(cold):
        if cold[key] != proposed[key]:
            raise SystemExit(f"Local proposal and cold decision differ in mode {key[0]}\n"
                             f"Cold {cold[key]}\nLocal {proposed[key]}")
    return cold


def verify(jar, work, client, traces):
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row), INPUTS)

    def observe(cases, *, votes=False, schedules=None):
        (client / "crates/abci/snapshots.json").write_text(json.dumps(cases))
        if votes:
            return vote_histories(client, schedules)
        rows = replay(client, "snapshot::replay", None, ignored=True)
        return index((typed(history, Row) for history in rows), INPUTS)

    independent = forge(work)
    driven = forge(work, model)
    if independent != driven:
        raise SystemExit("Independent and TLC schedules produced different contract words")
    compare(jar, SCENARIO, MODULE, Row, model, observe(driven), observe(independent),
            controls, traces)

    models = {
        scenario: index(tlc(jar, scenario, module=MODULE, row_type=Vote), keys)
        for scenario, keys in (("SnapshotVote", VOTES), ("SnapshotReplay", EARLY),
                               ("SnapshotRelease", LATE))
    }
    logs = observe(independent, votes=True)
    actual = observe(driven, votes=True, schedules=set().union(*models.values()))
    print(f"Cold and locally proposed block 128 agree on {len(actual)} schedules in both directions")
    for scenario, expected in models.items():
        compare(jar, scenario, MODULE, Vote, expected, actual,
                {key: logs[key] for key in expected}, vote_controls, traces)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Git revision of both sources")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna staking snapshots and committee decisions at {revision}", flush=True)
    with protocol(revision, "SnapshotTrace.t.sol") as work, TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        stock_consensus(client / "tools/etna-comet", "--pin-only")
        build_launcher(client, extra=("rotation_test.go",))
        verify(jar, work, client, args.traces)


if __name__ == "__main__":
    main()
