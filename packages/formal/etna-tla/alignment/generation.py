"""Compare the first blocks after recovery with EtnaStaking and the ABCI app."""

import argparse
import json
import os
import re
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from bond import controls_at, forge_rows
from check import REVISION, ROOT, changed, protocol, run, tlc
from client import index, replay, stage
from restart import build_launcher, compare, stock_consensus, typed
from snapshot import observations

MODES = range(1, 5)
HEIGHTS = range(121, 133)
SCHEDULES = {(m, *HEIGHTS) for m in MODES}
TESTS = {f"test_generation{m}()": m for m in MODES}
Bond = namedtuple("Bond", "mode step generation bitmap deposit count eff held snapshot "
                          "full total paid word")
Decision = namedtuple("Decision", "mode step generation bitmap signing following queued updates "
                                  "warm cold minimum waiting catching ready before after old")
Row = namedtuple("Row", (*Bond._fields, *Decision._fields[4:]))


def actions(model):
    return ",".join(str(x) for key in sorted(model) for row in model[key] for x in row[:5])


def merge(bonds, decisions):
    if len(bonds) != len(HEIGHTS) or len(decisions) != len(HEIGHTS):
        raise SystemExit("Incomplete recovery history")
    rows = []
    for b, d in zip(bonds, decisions, strict=True):
        if b[:4] != d[:4]:
            raise SystemExit(f"Staking call disagrees with the ABCI header {b} vs {d}")
        rows.append(Row(*b, *d[4:]))
    return tuple(rows)


def seat_slot(lines):
    slots = [line[5:] for line in lines if line.startswith("SLOT ")]
    if len(slots) != 1 or not re.fullmatch(r"0x[0-9a-fA-F]{64}", slots[0]):
        raise SystemExit("Expected one complete key-to-seat slot from Forge")
    return slots[0]


def observe(work, client, model=None):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if model is None:
        env.pop("ETNA_GENERATION_STEPS", None)
    else:
        env["ETNA_GENERATION_STEPS"] = actions(model)
    output = run(["forge", "test", "--offline", "-vv", "--json", "--match-contract",
                  "^GenerationTraceTest$"], work, env=env, timeout=300)
    tests = json.loads(output)["alignment/GenerationTrace.t.sol:GenerationTraceTest"]["test_results"]
    bonds = index(forge_rows(tests, TESTS, "GENERATION", Bond), SCHEDULES)
    cases = observations(tests, MODES, HEIGHTS, "generation")
    words = [(key[0], seat_slot(tests[f"test_generation{key[0]}()"]["decoded_logs"]),
              [(r.step, r.word) for r in bonds[key]]) for key in sorted(bonds)]
    # ABCI sees the raw snapshot and the live mapping, never the predicted
    # miss bit, active set, queued set or validator updates.
    abci = client / "crates/abci"
    (abci / "snapshots.json").write_text(json.dumps(cases))
    (abci / "seat-words.json").write_text(json.dumps(words))
    actual = replay(client, "generation::replay", None, ignored=True)
    decisions = index((typed(rows, Decision) for rows in actual), SCHEDULES)
    return {key: merge(bonds[key], decisions[key]) for key in sorted(bonds)}


def controls(logs):
    bad = []
    for rows in logs.values():
        first = next(i for i, row in enumerate(rows) if row.generation == 1)
        fallback = rows[0].mode == 4
        bad.extend(controls_at(rows, first))
        h = rows[first].step
        bad.extend([changed(rows, 0, waiting=1),
                    changed(rows, 0, catching=1),
                    changed(rows, first-1, after=h-1),
                    changed(rows, first, before=h, ready=2),
                    changed(rows, first, old=0),
                    changed(rows, first+1, before=0),
                    changed(rows, -1, old=rows[-1].step)])
        if rows[0].mode in (2, 4):
            bad.extend([changed(rows, first, signing=1, following=1),
                        changed(rows, first+1, signing=1),
                        changed(rows, first, queued=300 if fallback else 1,
                                updates=5 if fallback else 2, cold=2 if fallback else 3),
                        changed(rows, -1, warm=1),
                        changed(rows, -1, cold=2 if fallback else 3)])
        bad.extend([changed(rows, first-1, count=0),
                    changed(rows, first-1, bitmap=0),
                    changed(rows, first-1, queued=300),
                    changed(rows, first, signing=200),
                    changed(rows, first, bitmap=8, count=0, eff=3200, paid=300, total=7500),
                    changed(rows, first, total=11000, queued=350),
                    changed(rows, first+1, signing=300),
                    changed(rows, first+2, signing=300 if fallback else 1),
                    changed(rows, first+3, bitmap=8 if fallback else 0, count=int(fallback)),
                    changed(rows, first+3, signing=300 if rows[first+3].signing == 350 else 350)])
    return bad


RecoveredRow = namedtuple("RecoveredRow", "mode step generation head target matched ready fatal outcome")
# The old process is outside this comparison. InitChain (1) publishes no
# trust target. A missing read (2) can precede the definitive reply (3).
# The driver requests the first new commit (4) only on the matching path.
RECOVERED_INPUTS = {
    (mode, 1, *wait, 3, *((4,) if mode == 1 else ()))
    for mode in (1, 2, 3) for wait in ((), (2,))
}


def recovered_controls(logs):
    for schedule, rows in logs.items():
        yield changed(rows, 0, generation=0)
        yield changed(rows, 0, ready=1)
        yield changed(rows, 0, target=6)
        if schedule[2] == 2:
            yield changed(rows, 1, target=0)
            yield changed(rows, 1, fatal=1)
            yield changed(rows, 1, matched=1, ready=1)
        if schedule[0] == 1:
            yield rows[:-1]
            yield changed(rows, -2, matched=0)
            yield changed(rows, -2, ready=0)
            yield changed(rows, head=6)
            yield changed(rows, target=7)
        else:
            yield changed(rows, fatal=0)
            yield changed(rows, matched=1, ready=1, fatal=0, outcome=3)
            yield changed(rows, fatal=0, outcome=2)


def verify_recovered(jar, client, traces):
    module = "RecoveredTrace"
    scenario = "RecoveryGeneration"
    model = index(tlc(jar, scenario, module=module, row_type=RecoveredRow), RECOVERED_INPUTS)

    def observe(schedules):
        rows = replay(client, "recovered::replay", schedules)
        return index((typed(history, RecoveredRow) for history in rows), RECOVERED_INPUTS)

    independent = observe(None)
    actual = observe(model.keys())
    compare(jar, scenario, module, RecoveredRow, model, actual, independent,
            recovered_controls, traces, peer="ABCI")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Git revision of both packages")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna recovery and staking snapshots at {revision}", flush=True)
    model = index(tlc(jar, "Generation", module="GenerationTrace", row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp, protocol(revision, "GenerationTrace.t.sol") as work:
        client = stage(Path(temp), revision)
        verify_recovered(jar, client, args.traces)
        stock_consensus(client / "tools/etna-comet", "--pin-only")
        build_launcher(client, extra=("rotation_test.go", "generation_test.go"))
        driven = observe(work, client, model)
        native = observe(work, client)
    compare(jar, "Generation", "GenerationTrace", Row, model, driven, native,
            controls, args.traces, peer="Forge/ABCI/Comet")


if __name__ == "__main__":
    main()
