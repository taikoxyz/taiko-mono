"""Compare an operator gap between retirement and the first replacement home."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import cutover
import rejoin
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from cutover import SCENARIO
from devnet import decode, images, run_case
from restart import compare

MODULE = "RetiredTrace"
# During the gap, L1 either advances alone, invalidates the nonce or recovers again.
# Every case retries the retired app after the gap. Some also retry it before.
Row = namedtuple("Row", ("action", *cutover.Row._fields[1:], "home", "g1", "g2"))
DRIVEN = {(0, 0), (1, 1), (2, 0)}
NATIVE = {(0, 1): "unchanged", (1, 0): "invalidate", (2, 1): "advance"}


def schedule(rows):
    if not rows or any(row[:2] != rows[0][:2] for row in rows):
        raise SystemExit("Empty or mixed retirement inputs")
    key = rows[0][:2]
    if key not in DRIVEN and key not in NATIVE:
        raise SystemExit("Unknown retirement inputs")
    events = (1, 3) + (4,) * rows[0].retry + (11, 4, 5, 6, 7)
    if tuple(row.event for row in rows) != events:
        raise SystemExit("Missing or reordered retirement observations")
    return key


def project(rows):
    schedule(rows)
    return cutover.project_samples(rows)


def index(histories, expected):
    return cutover.index(histories, expected, schedule)


def shutdown_paths(histories):
    return rejoin.shutdown_paths(histories, lambda rows: index(rows, DRIVEN), event=3)


def controls(logs):
    yield from cutover.controls(logs)
    for rows in logs.values():
        yield changed(rows, -5, old_kept=0)
        yield changed(rows, -4, old_kept=0)
        yield changed(rows, -3, home=0)
        yield changed(rows, -3, g1=rows[-3].g2, g2=rows[-3].g1)
        yield rows[:-5] + rows[-4:-3] + rows[-5:-4] + rows[-3:]
        if rows[-5].generation == 2:
            yield changed(rows, -5, generation=1)
            yield changed(rows, -3, domain=1, g1=1, g2=0)


def observe(client, executable, pins, model=None, traces=False):
    expected = NATIVE if model is None else sorted(model)
    results = []
    for key in expected:
        if model is None:
            test, inputs = NATIVE[key], None
        else:
            test, inputs = "from_model", schedule(model[key])
        output = run_case(client, executable, pins, f"cutover::retired::{test}",
                          "ETNA_RETIRED", inputs, package="bin/client")
        raw = decode(output, Row)
        if schedule(raw) != key:
            raise SystemExit("Wrong retirement inputs")
        if traces:
            print(test, "raw", *Row._fields, flush=True)
            for row in raw:
                print(" ", *row, flush=True)
        results.append(project(raw))
    return index(results, expected)


def sources():
    paths = (*HERE.glob(f"{MODULE}.*"), HERE / "retired.py")
    return {**cutover.sources(), **{path: path.read_bytes() for path in paths}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna retirement gap at {revision}", flush=True)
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
        raise SystemExit("Retirement inputs changed during the run")
    model = rejoin.select_shutdown(paths, driven)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="retired validator devnet", control_batch=65)


if __name__ == "__main__":
    main()
