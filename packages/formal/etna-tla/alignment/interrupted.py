"""Compare interrupted operator installations and same-home first-vote replay."""

import argparse
from pathlib import Path
from tempfile import TemporaryDirectory

import cutover
import rejoin
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from cutover import DRIVEN, SCENARIO, Row
from devnet import decode, images, run_case
from restart import compare

MODULE = "InterruptedTrace"
NATIVE = {(0, 1): "both", (1, 0): "pending"}


def schedule(rows):
    if not rows:
        raise SystemExit("Empty interruption history")
    before = () if rows[0].cancel else (8,)
    after = (9, 10) if rows[0].cancel or rows[0].retry else ()
    return cutover.schedule(rows, before, after)


def project(rows):
    schedule(rows)
    return cutover.project_samples(rows)


def index(histories, expected):
    return cutover.index(histories, expected, schedule)


def shutdown_paths(histories):
    return rejoin.shutdown_paths(histories, lambda rows: index(rows, DRIVEN), event=3)


def controls(logs):
    yield from cutover.controls(logs)
    for trace in logs.values():
        for i, row in enumerate(trace):
            if row.event == 8:
                yield changed(trace, i, vote=row.cut + 1)
            if row.event in (9, 10):
                yield changed(trace, i, vote=0)
                yield changed(trace, i, old_kept=0)
            if row.event == 9:
                yield trace[:i] + (trace[i+1], row) + trace[i+2:]
            if row.event == 10:
                yield changed(trace, i, key=0)


def observe(client, executable, pins, model=None, traces=False):
    expected = NATIVE if model is None else sorted(model)
    results = []
    for key in expected:
        if model is None:
            test, inputs = NATIVE[key], None
        else:
            events = {row.event for row in model[key]}
            test = "from_model"
            inputs = (*schedule(model[key]), int(8 in events), int(9 in events))
        output = run_case(client, executable, pins, f"cutover::interrupted::{test}",
                          "ETNA_INTERRUPTED", inputs, package="bin/client")
        raw = decode(output, Row)
        if schedule(raw) != key:
            raise SystemExit("Wrong interruption inputs")
        if traces:
            print(test, "raw", *Row._fields, flush=True)
            for row in raw:
                print(" ", *row, flush=True)
        results.append(project(raw))
    return index(results, expected)


def sources():
    paths = (*HERE.glob(f"{MODULE}.*"), HERE / "interrupted.py")
    return {**cutover.sources(), **{path: path.read_bytes() for path in paths}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna interrupted recovery at {revision}", flush=True)
    jar = args.jar.resolve(strict=True)
    start = sources()
    paths = shutdown_paths(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    model = paths[1]
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = rejoin.build(client, cutover=True)
        driven = observe(client, executable, pins, model, args.traces)
        native = observe(client, executable, pins, traces=args.traces)
    if sources() != start:
        raise SystemExit("Interrupted recovery inputs changed during the run")
    model = rejoin.select_shutdown(paths, driven)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="interrupted recovery devnet", control_batch=75)


if __name__ == "__main__":
    main()
