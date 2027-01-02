"""Compare fresh generation-zero startup through the first commit and store reopen."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from client import index, replay, stage
from restart import compare, typed


Row = namedtuple("Row", "mode step finalized outcome stored published initial head anchor "
                        "info_height info_hash init_hash withdrawn lookup following after updates bft")
SCHEDULES = {
    (1, 4, 8, 9, 6, 8),
    (2, 1, 2, 4, 6, 8, 9),
    (3, 2, 5, 8, 6, 8, 9, 6, 8),
    (4, 4, 7, 6, 8, 9),
    (5, 1, 2, 3),
    (6, 5, 7),
    (7, 5, 8, 9, 6, 8),
    (8, 5, 8, 9, 6, 8),
    (9, 4, 8, 6, 8, 9),
}


def observe(client, model=None):
    rows = replay(client, "startup::start", None if model is None else set(model))
    return index([typed(trace, Row) for trace in rows], SCHEDULES)


def controls(logs):
    alternative = {1: 3, 2: 1, 3: 2, 4: 5, 5: 4, 6: 4, 7: 4}
    for trace in logs.values():
        for i, row in enumerate(trace):
            yield trace[:i] + trace[i+1:]
            yield trace[:i] + (row,) + trace[i:]
            yield changed(trace, i, finalized=row.finalized + 1)
            yield changed(trace, i, outcome=alternative[row.outcome])
            yield changed(trace, i, anchor=64 if row.anchor == 65 else 65)
            for field in ("stored", "published", "initial", "head", "info_height", "withdrawn"):
                yield changed(trace, i, **{field: 1 - getattr(row, field)})
            yield changed(trace, i, bft=1_760_000_002 if row.bft else 1_760_000_768)
            yield changed(trace, i, updates=0 if row.updates else 6)
            yield changed(trace, i, lookup=64 if row.lookup == 65 else 65)
            for field in ("info_hash", "init_hash", "following", "after"):
                yield changed(trace, i, **{field: 2 if getattr(row, field) == 1 else 1})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path, help="path to tla2tools.jar")
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna generation-zero startup at {revision}", flush=True)
    model = index(tlc(jar, "StateSync", module="LaunchTrace", row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        native = observe(client)
        driven = observe(client, model)
    compare(jar, "StateSync", "LaunchTrace", Row, model, driven, native, controls,
            args.traces, peer="startup ABCI", control_batch=80)


if __name__ == "__main__":
    main()
