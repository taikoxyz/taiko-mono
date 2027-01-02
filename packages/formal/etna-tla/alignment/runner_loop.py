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


CollectionRow = namedtuple("CollectionRow", "mode period event now l1 generation checkpoint changed "
                           "available tip reads proofs blocks sends end")
COLLECT_DRIVEN = {(mode, (10, 20)[mode % 2]) for mode in range(9)}
COLLECT_NATIVE = {(mode, (20, 10)[mode % 2]) for mode in range(9)}


def collection_index(histories, expected=COLLECT_DRIVEN | COLLECT_NATIVE):
    logs = by_input(histories, expected, inputs=lambda row: row[:2])
    for key, rows in logs.items():
        # A failed status after settlement still needs a successful idle poll.
        tail = [0, 1] if key == (8, 20) else [1]
        landing = len(rows) - len(tail) - 1
        if ([r.event for r in rows] != list(range(1, len(rows)+1))
                or landing < 1 or [i for i, r in enumerate(rows) if r.sends] != [landing]
                or rows[landing].sends != 1 or [r.available for r in rows[landing+1:]] != tail):
            raise SystemExit(f"Incomplete collection polls for {key}")
    return logs


def observe_collection(client, model=None):
    output = lander(client, "collection", None if model is None else sorted(model))
    rows = parse(output, (client / "crates/lander").resolve(), CollectionRow)
    return collection_index(rows, COLLECT_NATIVE if model is None else COLLECT_DRIVEN)


def collection_controls(logs):
    for (mode, period), rows in logs.items():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in row._fields[3:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        if mode == 8:
            # A stale backoff would delay every poll after the second error by ten seconds.
            yield rows[:4] + tuple(r._replace(now=r.now+10) for r in rows[4:])
        if (mode, period) == (2, 20):
            # Keep the interval between the landing and the idle poll intact.
            yield rows[:-2] + tuple(r._replace(now=r.now-15) for r in rows[-2:])
        if mode in (3, 4, 5, 6):
            # Keep the old deadline across a reset and finish at the
            # first poll that could use it, with consecutive event IDs.
            cut, at = (3, 25) if period == 10 else (2, 40)
            yield rows[:cut] + tuple(
                r._replace(event=cut+1+j, now=at+period*j) for j, r in enumerate(rows[-2:])
            )


def run_collection(client, jar, traces):
    native = observe_collection(client)
    model = collection_index(tlc(jar, "Collection", module="CollectionTrace", row_type=CollectionRow))
    selected = {key: model[key] for key in COLLECT_DRIVEN}
    driven = observe_collection(client, selected)
    compare(jar, "Collection", "CollectionTrace", CollectionRow, selected, driven, native,
            collection_controls, traces, peer="Runner::run", control_batch=100,
            control_key=lambda rows: rows[0][:2])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    parser.add_argument("--collection", action="store_true",
                        help="follow the wait for a small batch before proof requests")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna runner loop at {revision}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        tests = client / "crates/lander/src/runner/tests"
        tests.mkdir(exist_ok=True)
        fixture = "collection" if args.collection else "runner_loop"
        shutil.copyfile(HERE / f"{fixture}.rs", tests / f"{fixture}.rs")
        with tests.with_suffix(".rs").open("a") as out:
            out.write(f"\nmod {fixture};\n")
        if args.collection:
            return run_collection(client, jar, args.traces)
        native = observe(client)
        model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
        driven = observe(client, model)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="Runner::run", control_batch=100, control_key=lambda rows: rows[0][:2])


if __name__ == "__main__":
    main()
