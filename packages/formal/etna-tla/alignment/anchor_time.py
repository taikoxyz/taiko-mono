"""Compare the app's anchor confirmation timer against the local L1 read model."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import compare, typed

Row = namedtuple("Row", "mode step delta reply ms header canonical outcome")
# Only the timestamp offset and the RPC samples belong to the caller.
SAMPLES = {
    1: (12, (1,) * 7),
    2: (13, (1,) * 8),
    3: (14, (1,) * 7 + (3,)),
    4: (12, (1,) * 6 + (3,)),
    5: (12, (1,) * 5 + (2, 1, 1)),
    6: (12, (1,) * 5 + (5, 1, 3)),
    7: (13, (4,) * 7),
    8: (13, (4,) * 5 + (1, 4, 4)),
    9: (12, (1,) * 4 + (4,) * 3),
    10: (12, (1,) * 3 + (2,) + (1,) * 4),
}
NATIVE = {
    **SAMPLES,
    11: (1, (5,) * 7),
    12: (2, (5,) * 8),
    13: (12, (5,) * 3 + (1,) * 4),
    14: (13, (5,) * 3 + (1,) * 4 + (3,)),
}


def histories(traces, samples=SAMPLES):
    result = {}
    for rows in traces:
        if not rows or rows[0].mode not in samples or rows[0].mode in result:
            raise SystemExit(f"Missing, unexpected or duplicate timing history {rows}")
        mode = rows[0].mode
        delta, replies = samples[mode]
        expected = [(mode, i, delta, reply) for i, reply in enumerate(replies, 1)]
        if [row[:4] for row in rows] != expected:
            raise SystemExit(f"Different anchor samples or read order in {rows}")
        result[mode] = rows
    if result.keys() != samples.keys():
        raise SystemExit(f"Missing timing histories {samples.keys() - result.keys()}")
    return result


def actions(model):
    return {(rows[0].mode, rows[0].delta, *(row.reply for row in rows)) for rows in model.values()}


def observe(client, model=None):
    logs = replay(client, "anchor_time::reads", None if model is None else actions(model))
    return histories((typed(rows, Row) for rows in logs), NATIVE if model is None else SAMPLES)


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            yield changed(rows, i, ms=row.ms - 1 if row.ms else 1)
            yield changed(rows, i, header=0 if row.header else 66)
            yield changed(rows, i, canonical=0 if row.canonical else 67)
            yield changed(rows, i, outcome=0 if row.outcome else 1)
            if not row.outcome:
                # Return a premature halt at this poll, dropping the rest of the reads.
                yield changed(rows, i, outcome=3 if row.canonical else 2)[:i + 1]
            elif row.outcome in (2, 3):
                yield changed(rows, i, outcome=5 - row.outcome)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true", help="print observations from the native run")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna anchor confirmation timing at {revision}", flush=True)
    model = histories(tlc(jar, "Anchor", module="AnchorTimeTrace", row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        native = observe(client)
        driven = observe(client, model)
    compare(jar, "Anchor", "AnchorTimeTrace", Row, model, driven, native,
            controls, args.traces, peer="anchor timer", control_batch=100)


if __name__ == "__main__":
    main()
