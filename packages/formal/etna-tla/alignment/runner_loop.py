"""Match the real lander polling loop against a timed second-job interruption."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from publication import lander, parse
from restart import compare
from wait import index as by_input

MODULE = "RunnerLoopTrace"
SCENARIO = "RunnerLoop"
Row = namedtuple("Row", "mode rival event now frontier p h reads proofs sends end pending receipts")
DRIVEN = {(0, 0), (1, 9), (2, 12), (3, 0)}
NATIVE = {(0, 9), (0, 12), (1, 0), (1, 12), (2, 0), (2, 9), (3, 12)}


def index(histories, expected=DRIVEN):
    logs = by_input(histories, expected, inputs=lambda row: row[:2])
    for key, trace in logs.items():
        if tuple(row.event for row in trace) != tuple(range(1, 8)):
            raise SystemExit(f"Incomplete runner polls for {key}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in row._fields[3:]:
                delta = 5 if field == "pending" else 1
                yield changed(rows, i, **{field: getattr(row, field) ^ delta})
        # Keep the whole suffix consistent after one uncapped delay.
        yield rows[:4] + tuple(row._replace(now=row.now+10) for row in rows[4:])
        if rows[0].rival == 9:
            yield changed(rows, 4, p=9, reads=3)
        if rows[0].mode in (2, 3):
            yield changed(rows, 2, proofs=1, reads=6)


def observe(client, model=None):
    output = lander(client, "runner_loop", None if model is None else sorted(model))
    return index(parse(output, (client / "crates/lander").resolve(), Row),
                 NATIVE if model is None else DRIVEN)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna runner loop at {revision}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        tests = client / "crates/lander/src/runner/tests"
        tests.mkdir(exist_ok=True)
        shutil.copyfile(HERE / "runner_loop.rs", tests / "runner_loop.rs")
        with tests.with_suffix(".rs").open("a") as out:
            out.write("\nmod runner_loop;\n")
        native = observe(client)
        model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
        driven = observe(client, model)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="Runner::run", control_batch=100, control_key=lambda rows: rows[0][:2])


if __name__ == "__main__":
    main()
