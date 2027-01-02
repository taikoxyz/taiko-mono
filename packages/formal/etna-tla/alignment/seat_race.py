"""Compare seat admission and parent miss bits with EtnaStaking and etna-core."""

import argparse
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from bond import controls_at, forge_rows
from check import HERE, REVISION, ROOT, changed, protocol, run, tlc
from client import index, stage
from restart import compare

Row = namedtuple("Row", "mode step missing action bitmap winner word_a word_b count1 count3 "
                       "eff_a eff_b issued paid occupied snapshot full total saved_a saved_b")
HEIGHTS = tuple(range(124, 133))
SCHEDULES = {(mode, *HEIGHTS) for mode in range(1, 5)}
TESTS = {f"test_race{mode}()": mode for mode in range(1, 5)}


def histories(traces):
    logs = index(traces, SCHEDULES)
    for trace in logs.values():
        if any(row.missing not in (0, 1) or row.action not in range(4) for row in trace):
            raise SystemExit(f"Invalid input in seat race {trace[0].mode}")
    return logs


def parent_inputs(rows):
    # Before the first observation A holds seat 3. A release, claim
    # or retry in block H can first change the bitmap in H+1.
    return [(row.mode, row.step, row.missing,
             rows[i-1].word_a if i and rows[i-1].mode == row.mode else 0x301)
            for i, row in enumerate(rows)]


def steps(rows, masks):
    if not isinstance(masks, list) or len(masks) != len(rows):
        raise SystemExit("Missing or extra etna-core results")
    actions = []
    for row, result in zip(rows, masks):
        if (not isinstance(result, list) or any(type(x) is not int for x in result)
                or result != [row.mode, row.step, row.bitmap]):
            raise SystemExit(f"Unexpected mask at mode {row.mode}, block {row.step}: {result}")
        actions.append((row.mode, row.step, row.missing, row.action, result[2]))
    return actions


def replay(client, logs):
    rows = [row for key in sorted(logs) for row in logs[key]]
    env = {**os.environ, "ETNA_RACE_PARENTS": json.dumps(parent_inputs(rows))}
    env.setdefault("CARGO_PROFILE_TEST_DEBUG", "0")
    env.setdefault("CARGO_INCREMENTAL", "0")
    output = run(["cargo", "test", "--offline", "--locked", "-p", "etna-core",
                  "--test", "formal_seat_race", "--", "--nocapture"],
                 client, timeout=1200, env=env)
    lines = [line[5:] for line in output.splitlines() if line.startswith("ETNA ")]
    if len(lines) != 1:
        raise SystemExit("Expected one etna-core seat replay")
    return steps(rows, json.loads(lines[0]))


def forge(work, actions=None):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if actions is None:
        env.pop("ETNA_RACE_STEPS", None)
    else:
        env["ETNA_RACE_STEPS"] = ",".join(str(x) for row in actions for x in row)
    output = run(["forge", "test", "--offline", "-vv", "--json",
                  "--match-contract", "^SeatRaceTraceTest$"], work, env=env, timeout=300)
    suite = json.loads(output)["alignment/SeatRaceTrace.t.sol:SeatRaceTraceTest"]
    return histories(forge_rows(suite["test_results"], TESTS, "RACE", Row))


def controls(logs):
    bad = []
    for rows in logs.values():
        at = next(i for i, row in enumerate(rows) if row.action in (1, 2))
        bad.extend(controls_at(rows, at))
        bad.extend([changed(rows, at+1, winner=rows[at].winner),
                    changed(rows, at+1, word_a=rows[at+1].word_b),
                    changed(rows, at+2, bitmap=8 if rows[at+2].bitmap == 2 else 2),
                    changed(rows, at+2, count1=rows[at+2].count1 + 1),
                    changed(rows, at+3, count3=1),
                    changed(rows, -1, total=7000)])
    return bad


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Git revision of both packages")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna seat admission and parent lookup at {revision}", flush=True)
    model = histories(tlc(jar, "SeatRace", module="SeatRaceTrace", row_type=Row))
    with TemporaryDirectory() as temp, protocol(revision, "SeatRaceTrace.t.sol") as work:
        client = stage(Path(temp), revision)
        tests = client / "crates/etna-core/tests"
        tests.mkdir(exist_ok=True)
        shutil.copyfile(HERE / "seat_race.rs", tests / "formal_seat_race.rs")
        driven = forge(work, replay(client, model))
        native = forge(work)
        replay(client, native)
    compare(jar, "SeatRace", "SeatRaceTrace", Row, model, driven, native,
            controls, args.traces, peer="etna-core/Forge")


if __name__ == "__main__":
    main()
