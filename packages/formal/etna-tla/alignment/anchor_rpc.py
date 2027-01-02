"""Compare cold FinalizeBlock and its on-disk outcome over the real HTTP L1 adapter."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import compare, typed

Row = namedtuple("Row", "mode step event sample number disk anchor payload fatal")
# Each input describes one backend sample starting at a finalized-number query.
# The client must choose which other calls it needs.
DRIVEN = {
    1: (4,), 2: (1, 4), 3: (2, 4), 4: (3, 4), 5: (5, 5, 4),
    6: (6,), 7: (5,) * 7, 8: (7,), 9: (9,) * 7,
}
NATIVE = {
    **DRIVEN, 10: (5, 3, 2, 4), 11: (2, 1, 6),
    12: (5,) * 5 + (3, 5, 4), 13: (8,) + (5,) * 6,
    14: (8,) * 7, 15: (8, 8, 8, 8, 9, 8, 8),
}


def replies(rows):
    return tuple(row.sample for row in rows if row.event == 1 and row.sample)


def histories(traces, cases=DRIVEN):
    result = {}
    for rows in traces:
        if not rows:
            raise SystemExit("Empty RPC history")
        mode = rows[0].mode
        if (mode not in cases or mode in result or replies(rows) != cases[mode]
                or any(row.mode != mode or row.step != i for i, row in enumerate(rows, 1))):
            raise SystemExit(f"Unexpected RPC history {rows}")
        result[mode] = rows
    if cases.keys() != result.keys():
        raise SystemExit(f"Missing RPC schedules {cases.keys() - result.keys()}")
    return result


def actions(model):
    return {(mode, *replies(rows)) for mode, rows in model.items()}


def install(client):
    # Only this runner needs the HTTP responder. The pinned harness already uses Hyper.
    for directory, parent, name in (
        ("test-harness/src", "lib.rs", "rpc_fixture"),
        ("abci/src/app/tests/alignment", "../alignment.rs", "anchor_rpc"),
    ):
        dest = client / "crates" / directory
        shutil.copyfile(HERE / f"{name}.rs", dest / f"{name}.rs")
        with (dest / parent).open("a") as module:
            module.write(f"\npub mod {name};\n")


def observe(client, model=None):
    logs = replay(client, "anchor_rpc::confirm", None if model is None else actions(model))
    return histories((typed(rows, Row) for rows in logs), NATIVE if model is None else DRIVEN)


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            for field in ("number", "disk", "anchor", "payload", "fatal"):
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
            if row.event == 3:
                yield changed(rows, i, event=2)
        # An unavailable store must not appear to reopen normally or vice versa.
        yield changed(rows, -1, event=9 if rows[-1].event == 8 else 8)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true", help="show the native run")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna anchor RPC at {revision}", flush=True)
    model = histories(tlc(jar, "Anchor", module="AnchorRpcTrace", row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        install(client)
        native = observe(client)
        driven = observe(client, model)
    compare(jar, "Anchor", "AnchorRpcTrace", Row, model, driven, native,
            controls, args.traces, peer="HTTP L1 and ABCI", control_batch=72,
            control_key=lambda rows: rows[0].mode)


if __name__ == "__main__":
    main()
