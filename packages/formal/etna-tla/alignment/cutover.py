"""Compare an active validator across actual generation retirement and the first new commit."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import rejoin
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import decode, images, run_case
from restart import compare

MODULE = "CutoverTrace"
SCENARIO = "RecoveryCutover"
Row = namedtuple("Row", "cancel retry event generation nonce start cut published domain local "
                        "comet ready key vote voters app_exit launcher_stop old_kept old_fatal")
DRIVEN = {(0, 0), (1, 1)}
NATIVE = {(0, 1): "retry", (1, 0): "invalidate"}


def schedule(rows, before=(), after=()):
    if not rows or any(row[:2] != rows[0][:2] for row in rows):
        raise SystemExit("Empty or mixed cutover inputs")
    cancel, retry = rows[0][:2]
    if (cancel, retry) not in DRIVEN and (cancel, retry) not in NATIVE:
        raise SystemExit("Unknown cutover inputs")
    events = (1,) + (2,) * cancel + (3,) + (4,) * retry + (5,) + before + (6,) + after + (7,)
    if tuple(row.event for row in rows) != events:
        raise SystemExit("Missing, repeated or reordered cutover events")
    return cancel, retry


def project(rows):
    """Keep the old tip distinct from c, c+1 and the confirming successor c+2."""
    schedule(rows)
    return project_samples(rows)


def project_samples(rows):
    cut, tip = rows[0].cut, rows[0].local
    if cut == 0 or tip < cut + 3:
        raise SystemExit("Expected an unsettled suffix past the new successor")
    heights = {0: 0, cut: 1, cut + 1: 2, cut + 2: 3, tip: 4}
    samples = {1: (tip, tip, 0), 2: (tip, tip, 0), 3: (tip, 0, 0), 4: (tip, 0, 0),
               5: (0, 0, 0), 6: (cut, 0, cut + 1), 7: (cut + 1, cut + 2, cut + 1),
               8: (cut, 0, 0), 9: (cut, 0, cut + 1), 10: (cut, 0, cut + 1),
               11: (tip, 0, 0)}
    result = []
    for row in rows:
        if (row.cut != cut or row.start not in (0, cut) or
                (row.local, row.comet, row.vote) != samples[row.event]):
            raise SystemExit(f"Inconsistent cutover heights {row}")
        result.append(row._replace(cut=1, start=heights[row.start], local=heights[row.local],
                                   comet=heights[row.comet], vote=heights[row.vote]))
    return tuple(result)


def index(histories, expected, key_for=schedule):
    logs = {}
    for rows in histories:
        key = key_for(rows)
        if key not in expected or key in logs:
            raise SystemExit(f"Unexpected or duplicate cutover inputs {key}")
        logs[key] = rows
    if logs.keys() != set(expected):
        raise SystemExit("Missing cutover schedule")
    return logs


def shutdown_paths(histories):
    return rejoin.shutdown_paths(histories, lambda rows: index(rows, DRIVEN), event=3)


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            for field, value in row._asdict().items():
                yield changed(rows, i, **{field: rejoin.altered(field, value)})
            if row.old_fatal:
                yield changed(rows, i, old_fatal=0)
        closed = next(i for i, row in enumerate(rows) if row.event == 3)
        yield changed(rows, 0, old_kept=0)
        yield changed(rows, closed, old_kept=0)
        yield changed(rows, closed, app_exit=0)
        yield changed(rows, closed, launcher_stop=0)
        yield changed(rows, -2, ready=0)
        yield changed(rows, -1, vote=0)
        yield changed(rows, -1, comet=rows[-1].vote)
        yield changed(rows, -1, voters=2)


def observe(client, executable, pins, model=None, traces=False):
    expected = NATIVE if model is None else sorted(model)
    results = []
    for key in expected:
        if model is None:
            test, inputs = NATIVE[key], None
        else:
            test, inputs = "from_model", schedule(model[key])
        output = run_case(client, executable, pins, f"cutover::{test}", "ETNA_CUTOVER", inputs,
                          package="bin/client")
        raw = decode(output, Row)
        if schedule(raw) != key:
            raise SystemExit("Client ran the wrong cutover")
        if traces:
            print(test, "raw", *Row._fields, flush=True)
            for row in raw:
                print(" ", *row, flush=True)
        results.append(project(raw))
    return index(results, expected)


def sources():
    paths = (*HERE.glob(f"{MODULE}.*"), HERE / "cutover.rs", HERE / "cutover.py",
             HERE / "signer_progress.rs", HERE / "interrupted.rs", HERE / "retired.rs")
    return {**rejoin.sources(), **{path: path.read_bytes() for path in paths}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna recovery cutover at {revision}", flush=True)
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
        raise SystemExit("Cutover inputs changed during the run")
    model = rejoin.select_shutdown(paths, driven)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="recovery devnet", control_batch=90)


if __name__ == "__main__":
    main()
