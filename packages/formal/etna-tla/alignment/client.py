"""Replay the anchor, checkpoint, backpressure and signer choices against the pinned ABCI app."""

import argparse
import io
import json
import os
import shutil
import subprocess
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from check import HERE, REVISION, ROOT, changed, run, tlc

Row = namedtuple("Row", "mode step status head anchor cut target pin ready")
PressureRow = namedtuple("PressureRow", "mode step status head anchor cut "
                                        "included finalized proposed peer")
KeyRow = namedtuple("KeyRow", "mode step status disk el pending source held pin")
# Input coverage is specified independently of the observed verdicts.
ANCHOR = {(mode, 1, step) for mode in (1, 2, 3) for step in range(2, 7)}
CHECKPOINT = (
    {(4, 7), (5, 7), (6, 7), (8, 7, 8, 9)}
    | {(mode, 7, 8, 9, 10) for mode in (7, 9, 10, 25)}
    | {(mode, 7, 9, 8, 10) for mode in (7, 8, 9, 10, 25)}
    | {(mode, 7, *order, 11, 10) for mode in (7, 25) for order in ((8, 9), (9, 8))}
)
# 11 submits X, 12 includes the committed tip, 13 finalizes it and 14
# commits the local proposal. At 43 the last landing can remain in flight.
BACKPRESSURE = {
    (11, 11, 12, 13, 14, 12, 13, 14, 12, 13, 14),
    (13, 11, 14, 12, 13, 14),
} | {
    (*prefix, *landing, 14)
    for prefix in [(12, 11, 12, 13, 14), (13, 11, 12, 13, 14), (13, 11, 12, 14, 13)]
    for landing in [(), (12,), (12, 13)]
}
KEYS = {
    (14, 15, 16, 18, 19), (15, 16, 17, 18, 19),
    (16, 15, 16, 18, 19), (17, 16, 18, 19, 20, 21, 22),
    (18, 16, 18, 19, 20, 21, 22, 23, 24, 25, 21, 22, 26, 27),
    (19, 16, 18, 19, 20, 21, 22, 26, 27, 23, 24, 25, 28),
    (20, 16, 18, 19, 20, 21, 22, 26, 23, 24, 25, 29, 27, 28),
    (20, 16, 18, 19, 20, 21, 22, 26, 23, 29, 24, 25, 27, 28),
    (20, 16, 18, 19, 20, 21, 22, 26, 23, 29, 27, 24, 25, 28),
}
# For the 45 comparison, refresh trust after Commit(44) on every path.
REPLAYED = (16, 18, 19, 20, 21, 22, 26, 23, 29, 27, 24, 25)
HANDOVER = {
    (21, *REPLAYED, 30, 31, 35, 36),
    (22, *REPLAYED, 32, 33, 35, 36),
    (23, *REPLAYED, 34, 35, 36),
    (24, 16, 18, 19, 20, 21, 22, 26, 27, 23, 24, 25, 35, 36),
}
SCENARIOS = {
    "Anchor": (ANCHOR, "ClientTrace", Row),
    "Checkpoint": (CHECKPOINT, "ClientTrace", Row),
    "Backpressure": (BACKPRESSURE, "PressureTrace", PressureRow),
    "FallbackKeys": (KEYS, "FallbackTrace", KeyRow),
    "FallbackHandover": (HANDOVER, "FallbackTrace", KeyRow),
}
# Pin the independent Rust cases by input only, so dropping one fails the run.
INDEPENDENT = {
    (1, 1, 4), (2, 1, 5), (3, 1, 2), (1, 1, 3), (3, 1, 6),
    (4, 7), (5, 7), (6, 7), (7, 7, 8, 9, 10), (8, 7, 8, 9),
    (8, 7, 9, 8, 10), (9, 7, 9, 8, 10), (10, 7, 8, 9, 10),
    (11, 11, 12, 13, 14, 12, 13, 14, 12, 13, 14),
    (12, 11, 12, 13, 14, 12, 13, 14), (13, 11, 12, 13, 14, 12, 14),
    (13, 11, 12, 14, 13, 12, 13, 14), (13, 11, 14, 12, 13, 14),
    (7, 7, 9, 8, 11, 10), (25, 7, 8, 9, 10), (25, 7, 9, 8, 11, 10),
    *KEYS, *HANDOVER,
}


def index(histories, expected):
    result = {}
    for trace in histories:
        if not trace or any(row.mode != trace[0].mode for row in trace):
            raise SystemExit(f"Invalid history {trace}")
        key = (trace[0].mode, *(row.step for row in trace))
        if key in result:
            raise SystemExit(f"Duplicate history for {key}")
        result[key] = trace
    if result.keys() != expected:
        raise SystemExit(f"Missing schedules {expected - result.keys()}, "
                         f"extra {result.keys() - expected}")
    return result


def stage(root, revision):
    # The app and external lander compile their interfaces from this revision.
    archive = subprocess.check_output(
        ["git", "archive", "--format=zip", f"{revision}:packages", "taiko-client-rs",
         "protocol/contracts/layer2/etna/iface/IEtnaStaking.sol",
         "protocol/contracts/layer1/etna/iface/IEtnaInbox.sol"], cwd=ROOT, timeout=90,
    )
    with ZipFile(io.BytesIO(archive)) as files:
        files.extractall(root / "packages")
    vector = Path("testdata/etna_vectors/vectors.json")
    (root / vector).parent.mkdir(parents=True)
    (root / vector).write_bytes(subprocess.check_output(
        ["git", "show", f"{revision}:{vector.as_posix()}"], cwd=ROOT, timeout=60,
    ))
    client = root / "packages/taiko-client-rs"
    tests = client / "crates/abci/src/app/tests"
    (tests / "alignment").mkdir()
    shutil.copyfile(HERE / "client.rs", tests / "alignment.rs")
    for name in ("anchor.rs", "anchor_time.rs", "ballot.rs", "fallback.rs", "generation.rs", "late_wire.rs", "limit.rs",
                 "pressure.rs", "progress.rs", "recovered.rs", "restart.rs", "roster_wire.rs", "rotation.rs",
                 "snapshot.rs", "startup.rs", "successor.rs", "unzen_start.rs", "upgrade.rs", "wait.rs",
                 "wait_wire.rs"):
        shutil.copyfile(HERE / name, tests / "alignment" / name)
    (tests / "alignment/restart").mkdir()
    for name in ("execution.rs", "handshake.rs", "parent.rs", "resume.rs", "worker.rs",
                 "storage.rs", "write.rs", "recovery_vote.rs", "recovery_quorum.rs",
                 "recovery_confirm.rs", "recovery_rollover.rs", "recovery_finality.rs", "recovery_store.rs"):
        shutil.copyfile(HERE / name, tests / "alignment/restart" / name)
    with (tests / "mod.rs").open("a") as out:
        out.write("\nmod alignment;\n")
    return client


def replay(client, test, schedules, *, ignored=False, suite="alignment"):
    env = dict(os.environ)
    # The landed fixtures add modules to abci's test binary. Cargo can reuse
    # the other staged tree's binary when both share a target directory.
    if suite == "landed":
        cache = env.get("CARGO_TARGET_DIR") or env.get("CARGO_BUILD_TARGET_DIR") or client / "target"
        env["CARGO_TARGET_DIR"] = str(Path(cache) / "etna-sync")
    env.setdefault("CARGO_PROFILE_TEST_DEBUG", "0")
    env.setdefault("CARGO_INCREMENTAL", "0")
    if schedules is None:
        env.pop("ETNA_CLIENT_CASES", None)
    else:
        env["ETNA_CLIENT_CASES"] = json.dumps(sorted(schedules))
    # Keep the marker and observations separate even with a single
    # libtest thread, which can put status text before uncaptured rows.
    env.pop("RUST_TEST_NOCAPTURE", None)
    marker = "staged_workspace_ignored" if ignored else "staged_workspace"
    output = run(
        ["cargo", "test", "--offline", "--locked", "-p", "abci", "--lib",
         f"app::tests::{suite}::{test}", "--", "--exact", "--show-output",
         f"app::tests::alignment::{marker}", *(["--ignored"] if ignored else [])],
        client, timeout=1200, env=env,
    )
    # A fresh process can still run the binary of a different staging
    # directory. Check its compile-time identity before accepting any rows.
    expected = (client / "crates/abci").resolve()
    lines = output.splitlines()
    if [line for line in lines if line.startswith("ETNA-WORKSPACE ")] != [f"ETNA-WORKSPACE {expected}"]:
        raise SystemExit("ABCI binary does not identify the staged workspace. "
                         "Use a separate CARGO_TARGET_DIR or rerun sequentially.")
    return [json.loads(line.removeprefix("ETNA ")) for line in lines
            if line.startswith("ETNA ")]


def observe(client, schedules=None):
    # Named tuples with different field names compare equal by position.
    # Decode with the same schema the scenario uses for its TLC projection.
    schemas = {key[0]: row for inputs, _, row in SCENARIOS.values() for key in inputs}
    traces = []
    for mode, rows in replay(client, "replay", schedules):
        if mode not in schemas:
            raise SystemExit(f"Unknown ABCI schedule mode {mode}")
        row_type = schemas[mode]
        trace = tuple(row_type(mode, *row) for row in rows)
        if any(type(x) is not int or x < 0 for row in trace for x in row):
            raise SystemExit(f"Invalid ABCI observation {trace}")
        traces.append(trace)
    return index(traces, INDEPENDENT if schedules is None else schedules)


def controls(scenario, logs):
    if scenario == "FallbackHandover":
        local, peer, cold, stored = (logs[key] for key in sorted(HANDOVER))
        bad = [
            changed(local, 6, source=2),  # Missed rotation at FinalizeBlock(44).
            changed(local, 7, source=3),  # Lost pending result still visible.
            changed(local, 8, source=2),  # Replay lost the members for 46.
            changed(stored, 8, source=2),  # Reopened with the previous candidate.
            changed(local, -4, status=1),  # Built without the list.
            changed(local, -4, held=1),
            changed(local, -3, held=0),
            changed(peer, -4, status=2),  # Rejected instead of waiting.
            changed(peer, -4, el=45),
            changed(peer, -3, status=2),
            changed(peer, -3, source=1),  # Changed signers before FinalizeBlock.
            changed(cold, -3, el=44),  # Waited before forkchoice.
            changed(cold, -3, pending=45),
            changed(cold, -3, disk=45),
            changed(cold, -3, held=1),
            changed(cold, -3, source=1),  # No response yet.
            cold[:-3] + cold[-2:],  # Skipped the cold wait.
            changed(stored, -3, held=0),
            stored[:-2] + (cold[-3]._replace(mode=24, held=1),) + stored[-2:],
        ]
        for trace in (local, peer, cold, stored):
            bad.extend([
                changed(trace, -2, source=3),  # Retained the set signing 46.
                changed(trace, -2, disk=45),
                changed(trace, -2, pending=0),
                changed(trace, source=3),
                changed(trace, held=0),
                trace[:-1],
            ])
        return bad
    if scenario == "FallbackKeys":
        (warm, cold, prefetched, candidate, cache, disk,
         before, during, after) = (logs[key] for key in sorted(KEYS))
        return [
            warm[1:],  # An immediate verdict despite the missing list.
            changed(warm, 0, el=42),
            changed(warm, 1, status=2),
            changed(warm, 1, held=0),
            changed(warm, 2, disk=42),
            changed(warm, pending=42),
            changed(cold, 0, status=1),
            cold[:1] + cold[2:],  # No wait after the cold forkchoice update.
            changed(cold, 1, el=41),
            changed(cold, 1, pending=42),
            changed(cold, 2, source=2),
            changed(cold, held=0),
            prefetched[1:],  # Proposal still needs keys despite the usable candidate.
            changed(prefetched, source=1),
            changed(candidate, 1, held=1),
            candidate[:1] + (cold[1]._replace(mode=17),) + candidate[1:],
            changed(candidate, 3, held=1),
            candidate[:4] + candidate[5:],  # Skipped the placeholder on the inherited anchor.
            changed(candidate, 4, status=1),
            changed(candidate, 4, el=44),
            changed(candidate, status=2),
            changed(candidate, held=0),
            candidate[:-1],
            changed(cache, 6, held=1),  # Uncommitted list survived a restart.
            changed(cache, 6, status=1),
            changed(cache, 7, status=1),  # A missing landing record restored trust.
            changed(cache, 7, pin=100),
            changed(cache, 8, pin=100),  # Same checkpoint, previous worker's L1 pin.
            changed(cache, 8, held=1),  # Checkpoint refresh also supplied the list.
            changed(cache, 9, status=1),
            cache[:9] + cache[10:],  # Skipped the second placeholder.
            cache[:10] + cache[11:],  # Finalized without fetching the list again.
            changed(cache, 11, disk=44),
            changed(cache, 11, el=43),
            changed(cache, 11, pending=0),
            changed(cache, held=0),
            changed(disk, 6, held=0),
            changed(disk, 7, pending=44),
            changed(disk, 8, held=0),  # Lost a committed list on restart.
            changed(disk, 9, status=1),
            changed(disk, 10, status=0),
            changed(disk, 10, pin=102),
            changed(disk, status=2),
            changed(disk, held=0),
            disk[:-1],
            changed(before, 7, el=43),  # Lost the already executed tip.
            changed(before, 7, pending=44),
            changed(before, 7, held=1),
            changed(before, 9, held=1),
            changed(before, 10, source=1),
            changed(before, 10, status=0),  # Replay ignored the successful trust poll.
            changed(during, 8, held=1),  # Cold replay restored the lost prefetch.
            changed(during, 8, status=44),  # A later poll cannot change an earlier FCU.
            changed(during, 9, pending=0),
            changed(during, 10, disk=44),
            changed(after, 9, held=1),
            after[:8] + after[9:],  # Commit with no new FinalizeBlock.
            changed(after, 10, status=1),
            changed(after, 11, disk=43),
            changed(after, status=1),  # Cold Commit did not store a list.
        ]
    if scenario == "Anchor":
        wait = logs[1, 1, 4]
        return [
            wait[:-1],
            changed(wait, 0, status=1),  # Accepted before finality.
            changed(wait, anchor=102),  # Used the head instead of the witness.
            changed(logs[2, 1, 5], head=42),  # Committed after a contradiction.
            changed(logs[3, 1, 6], anchor=101),  # Moved an inherited anchor.
        ]
    if scenario == "Backpressure":
        stale = logs[11, 11, 12, 13, 14, 12, 13, 14, 12, 13, 14]
        limit = logs[12, 11, 12, 13, 14, 12, 13, 14]
        delayed = logs[13, 11, 12, 14, 13, 12, 13, 14]
        return [
            stale[:-1],
            changed(stale, 0, head=42, anchor=101),  # Committed over the limit.
            changed(limit, 1, status=3, proposed=42),  # Built on inclusion alone.
            changed(limit, 1, peer=1),  # Accepted an unfinalized witness.
            changed(limit, 5, peer=2),  # Applied proposer policy to a valid peer block.
            changed(limit, 2, status=1),  # Accepted inheritance after finality.
            changed(limit, 2, anchor=103, cut=42),  # Rewrote the parent before commit.
            changed(limit, 5, proposed=43),  # Moved while the parent still served.
            changed(delayed, 0, status=2, proposed=0),  # Rejected at exactly U.
            changed(delayed, 4, proposed=43),  # Replaced a usable final cut with a pending one.
            changed(delayed, anchor=103, cut=42),  # Committed an obsolete local build.
        ]
    early = logs[7, 7, 8, 9, 10]
    retry = logs[7, 7, 9, 8, 11, 10]
    mismatch = logs[25, 7, 9, 8, 11, 10]
    return [
        early[:-1],
        changed(early, 1, ready=1),  # Trusted without a landing record.
        changed(early, 2, cut=42),  # Used the latest target as the anchor cut.
        changed(early, pin=102),
        changed(logs[5, 7], status=6),  # Above-parent is not a hash conflict.
        changed(logs[8, 7, 8, 9], head=42),
        changed(logs[8, 7, 9, 8, 10], status=8),  # Detected at the wrong call.
        changed(logs[9, 7, 9, 8, 10], status=11),
        changed(logs[10, 7, 8, 9, 10], status=9, ready=1),
        changed(retry, -2, status=13),  # Halted on an unavailable record.
        changed(retry, -2, ready=1),
        changed(retry, status=13, ready=0),
        changed(logs[25, 7, 8, 9, 10], status=7),  # Retried an integrity error.
        changed(mismatch, status=9, ready=1),
        changed(mismatch, status=7),
        mismatch + (retry[-1]._replace(mode=25),),  # Recovered after a fatal read.
    ]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of the client")
    parser.add_argument("--traces", action="store_true", help="show independent ABCI observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna ABCI at {revision}", flush=True)
    model = {}
    for name, (inputs, module, row_type) in SCENARIOS.items():
        traces = tlc(jar, name, module=module, row_type=row_type)
        model.update(index(traces, inputs))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        logs = observe(client)
        actual = observe(client, model.keys())
    for key, trace in model.items():
        if actual[key] != trace:
            raise SystemExit(f"Schedule {key}\nTLC {trace}\nABCI {actual[key]}")
    for name, (inputs, module, row_type) in SCENARIOS.items():
        if args.traces:
            print("ABCI", *row_type._fields)
            for key in sorted(inputs & logs.keys()):
                for row in logs[key]:
                    print(" ", *row)
        print(f"{name} TLC -> ABCI: {len(inputs)} histories, "
              f"{sum(len(model[k]) for k in inputs)} observations")
        independent = {logs[k] for k in inputs & logs.keys()}
        bad = controls(name, logs)
        matched = tlc(jar, name, [*independent, *bad], module=module, row_type=row_type)
        if matched != independent or matched.intersection(bad):
            raise SystemExit(f"Missing {independent - matched}, "
                             f"unexpected {matched.intersection(bad) | (matched - independent)}")
        print(f"{name} ABCI -> TLC: {len(independent)} independent histories, "
              f"{len(bad)} negative controls rejected")


if __name__ == "__main__":
    main()
