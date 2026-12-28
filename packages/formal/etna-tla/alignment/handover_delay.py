"""Compare a stopped validator's return across two consecutive committee updates."""

import argparse
from collections import namedtuple
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory

import devnet
from check import REVISION, ROOT, changed, run, tlc
from client import stage
from restart import compare

MODULE = "HandoverDelayTrace"
SCENARIO = "HandoverDelay"
# The fourth schedule comes only from a Rust test. Here the shared
# validator can already participate in the single fallback commit.
DRIVEN = {(3, 139), (3, 140), (5, 140)}
SCHEDULES = {(3, 139): "shared_early", (3, 140): "shared_late",
             (5, 140): "candidate_late", (3, 138): "before_fallback"}
HEIGHTS = tuple(range(137, 144))
Row = namedtuple("Row", "node restart height checkpoint minimum signing following queued "
                        "updates power local_tip signed bit count first")


def index(histories, expected):
    logs = {}
    for rows in histories:
        if tuple(row.height for row in rows) != HEIGHTS:
            raise SystemExit("Missing or unordered handover observations")
        key = rows[0][:2]
        if key in logs or any(row[:2] != key for row in rows):
            raise SystemExit(f"Duplicate or mixed handover schedule {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Expected handover schedules {expected}, got {logs.keys()}")
    return logs


def flags(rows):
    # Only observed post-restart votes are nondeterministic. Everything
    # else, including H139 eligibility and first return, is an output.
    return tuple(row.signed for row in rows if row.height > row.restart)


def group(histories):
    groups = {key: {} for key in SCHEDULES}
    for rows in histories:
        if not rows or rows[0][:2] not in groups:
            raise SystemExit("Unexpected handover schedule")
        key = rows[0][:2]
        index([rows], {key})
        votes = flags(rows)
        if votes in groups[key]:
            raise SystemExit(f"Ambiguous handover for {key} and votes {votes}")
        groups[key][votes] = rows
    for key, paths in groups.items():
        if paths.keys() != set(product((0, 1), repeat=HEIGHTS[-1] - key[1])):
            raise SystemExit(f"Incomplete handover paths for {key}")
    return groups


def select(model, observations):
    if observations.keys() != model.keys():
        raise SystemExit("Incomplete handover schedules")
    selected = {}
    for key, rows in observations.items():
        votes = flags(rows)
        if votes not in model[key] or not any(votes):
            raise SystemExit(f"No confirmed return for {key} with votes {votes}")
        selected[key] = model[key][votes]
    return selected


def controls(logs):
    bad = []
    for (node, restart), rows in logs.items():
        for i, row in enumerate(rows):
            for field, value in row._asdict().items():
                bad.append(changed(rows, i, **{field: value ^ 1}))
        # Keep the same total but use the wrong shared key's power and
        # seat charge in the fallback commit. Also omit, repeat or reorder
        # the one-block fallback and drop both shared power updates.
        other = int(node == 5)
        wrong_key = (changed(rows, 2, power=0, signed=0) if rows[2].signed else
                     changed(rows, 2, power=other, bit=other, count=2 * other))
        bad.extend([wrong_key,
                    rows[:2] + rows[3:], rows[:3] + rows[2:],
                    rows[:2] + rows[2:4][::-1] + rows[4:], rows[:-1],
                    changed(changed(rows, 0, updates=4), 1, updates=4)])
        if node == 3 and restart in (139, 140):
            # Use the other return path with this process schedule. The
            # stored tip at 140 distinguishes them even if both miss 140.
            source = logs[node, 140 if restart == 139 else 139]
            bad.append(rows[:3] + tuple(row._replace(restart=restart) for row in source[3:]))
    return bad


def observe(client, executable, pins, key, *, native):
    test = SCHEDULES[key] if native else "driven"
    output = devnet.run_case(client, executable, pins, f"takeover::handover_delay::{test}",
                             "ETNA_HANDOVER", None if native else key)
    rows = index([devnet.decode(output, Row)], {key})[key]
    if not any(row.signed for row in rows if row.height > max(row.restart, 139)):
        raise SystemExit(f"No confirmed candidate return for {key}")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local client git revision")
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    start = devnet.sources(MODULE)
    model = group(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    print(f"HandoverDelay TLC exported {sum(map(len, model.values()))} histories", flush=True)
    print(f"Etna devnet at {revision}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = devnet.images(client)
        executable = devnet.build(client)
        forward = {key: paths for key, paths in model.items() if key in DRIVEN}
        driven = {key: observe(client, executable, pins, key, native=False) for key in sorted(forward)}
        native = {key: observe(client, executable, pins, key, native=True) for key in SCHEDULES}
    if devnet.sources(MODULE) != start:
        raise SystemExit("Model or devnet inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, select(forward, driven), driven, native, controls,
            args.traces, peer="devnet")


if __name__ == "__main__":
    main()
