"""Follow an executed forfeiture through two full stores and Rust committee selection."""

import argparse
import json
import os
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from bond import forge_rows
from check import REVISION, ROOT, changed, protocol, run, tlc
from client import index, stage
from restart import compare
from snapshot import Sets, merge_signing_sets, signing_sets

MODES = range(45, 53)
HEIGHTS = range(254, 387)
SCHEDULES = {(mode, *HEIGHTS) for mode in MODES}
TESTS = {f"test_forfeit{mode}()": mode for mode in MODES}
Bond = namedtuple("Bond", "mode step action outcome forfeited exit held eff paid word snapshot full total")
Row = namedtuple("Row", (*Bond._fields, *Sets._fields[-4:]))


def actions(model):
    return ",".join(str(x) for key in sorted(model) for row in model[key]
                    for x in (row.mode, row.step, row.action))


def merge(bonds, decisions):
    # Even a rejected owner transaction follows a successful system call.
    return merge_signing_sets(bonds, decisions, Row, lambda _: 1)


def observe(work, client, model=None):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if model is None:
        env.pop("ETNA_FORFEIT_STEPS", None)
    else:
        env["ETNA_FORFEIT_STEPS"] = actions(model)
    # One Forge test includes 259 block starts and 133 raw storage dumps.
    output = run(["forge", "test", "--offline", "-vv", "--json", "--gas-limit",
                  "350000000", "--match-contract", "^ForfeitTraceTest$"], work, env=env, timeout=300)
    results = json.loads(output)["alignment/ForfeitTrace.t.sol:ForfeitTraceTest"]["test_results"]
    bonds = index(forge_rows(results, TESTS, "FORFEIT", Bond), SCHEDULES)
    decisions = signing_sets(client, results, MODES, HEIGHTS, "forfeit")
    return {key: merge(bonds[key], decisions[key]) for key in sorted(bonds)}


def controls(logs):
    for (mode, *_), rows in logs.items():
        accepted = next(i for i, row in enumerate(rows) if row.outcome == 1)
        store = next(i for i, row in enumerate(rows) if row.total == 6000)
        yield rows[:accepted] + rows[accepted+1:]
        yield changed(rows, accepted, forfeited=0)
        yield changed(rows, accepted, paid=0)
        yield changed(rows, accepted+1, outcome=1)
        yield changed(rows, store, queued=2000)
        yield changed(rows, store+1, signing=0)
        yield changed(rows, store+2, signing=2000)
        yield changed(rows, forfeited=0)
        yield changed(rows, 320 - HEIGHTS.start, full=320)
        if mode in (51, 52):
            yield changed(rows, accepted-1, forfeited=1, paid=200, eff=1800)
            yield changed(rows, accepted-1, held=0, word=0)
        elif mode == 46:
            yield changed(rows, accepted, total=6000, queued=0)
        elif mode == 48:
            yield changed(rows, accepted, exit=256)
        elif mode == 49:
            yield changed(rows, accepted-1, outcome=1)
        elif mode == 50:
            yield changed(rows, accepted, eff=2300, paid=200)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Git revision of both packages")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna forfeiture and committee selection at {revision}", flush=True)
    model = index(tlc(jar, "Forfeit", module="ForfeitTrace", row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp, protocol(revision, "ForfeitTrace.t.sol") as work:
        client = stage(Path(temp), revision)
        native = observe(work, client)
        driven = observe(work, client, model)
    compare(jar, "Forfeit", "ForfeitTrace", Row, model, driven, native, controls,
            args.traces, peer="Forge/client", control_batch=9,
            control_key=lambda rows: (rows[0].mode, *HEIGHTS))


if __name__ == "__main__":
    main()
