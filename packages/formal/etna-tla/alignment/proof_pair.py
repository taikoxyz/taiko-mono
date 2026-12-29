"""Match the lander's concurrent SGX and SP1 requests against an HTTP fixture."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, ROOT, changed, run, tlc
from client import stage
from publication import dual_provider, lander, parse
from restart import compare
from wait import index as by_input

# The main comparison pin predates the two-task provider.
PAIR_REVISION = "ced0cb0a23b3c6a8549f1ea8c05b3debbb09325c"
MODULE = "ProofPairTrace"
SCENARIO = "ProofPair"
Row = namedtuple("Row", "mode first event p h posted completed failed reads held result sends frontier provider")
DRIVEN = {(mode, 1 + mode % 2) for mode in range(7)} | {(7, 1)}
NATIVE = {(mode, 2 - mode % 2) for mode in range(7)}


def actions(model):
    return sorted(model)


def index(histories, expected=DRIVEN):
    logs = by_input(histories, expected, inputs=lambda row: row[:2])
    for (mode, first), rows in logs.items():
        events = (1, 2, 3) if mode in (0, 5, 7) else (1, 2, 3, 4, 5)
        if tuple(row.event for row in rows) != events:
            raise SystemExit(f"Incomplete task sequence for {(mode, first)}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in row._fields[3:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        if rows[0].mode == 1:
            # A partial rival landing cannot change the retained request.
            yield changed(rows, -1, p=6, reads=6)
        if rows[0].mode == 3:
            yield changed(rows, -1, posted=3, completed=3)


def observe(client, model=None):
    output = lander(client, "proof_pair", None if model is None else actions(model))
    return index(parse(output, (client / "crates/lander").resolve(), Row),
                 NATIVE if model is None else DRIVEN)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=PAIR_REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna lander proof tasks at {pin}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        if not dual_provider(client):
            raise SystemExit(f"Lander at {pin} predates paired proof requests")
        tests = client / "crates/lander/src/runner/tests"
        tests.mkdir(exist_ok=True)
        shutil.copyfile(HERE / "proof_pair.rs", tests / "proof_pair.rs")
        with tests.with_suffix(".rs").open("a") as out:
            out.write("\nmod proof_pair;\n")
        native = observe(client)
        model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
        driven = observe(client, model)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="Runner and HTTP", control_batch=120, control_key=lambda rows: rows[0][:2])


if __name__ == "__main__":
    main()
