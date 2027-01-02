"""Follow one ABCI prefix through lander retries and back to proposal admission."""

import argparse
import json
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import index, replay, stage
from publication import lander, observations
from restart import compare, typed

Row = namedtuple("Row", "mode step reply reads proofs sends held result receipt latest checkpoint "
                        "status head anchor cut included finalized proposed peer")
# Poll inputs match PublicationTrace. Two finite prefixes stop while still blocked.
REPLIES = {1: [0], 2: [1, 0], 3: [3, 0], 4: [1, 3, 0], 5: [4, 0],
           6: [1, 1, 0], 7: [1, 4, 3, 0], 8: [1, 1], 9: [3]}
SCHEDULES = {(mode, 11, *([12] * len(replies)), *((13, 14, 14) if mode <= 7 else ()))
             for mode, replies in REPLIES.items()}


def actions(model):
    return [(key[0], [row.reply for row in model[key] if row.step == 12])
            for key in sorted(model)]


def check_polls(logs):
    seen = set()
    for entry in logs:
        if not isinstance(entry, list) or len(entry) != 2:
            raise SystemExit("Expected a mode and a sequence of lander polls")
        mode, polls = entry
        if (type(mode) is not int or mode in seen or mode not in REPLIES
                or not isinstance(polls, list)
                or any(not isinstance(p, dict) or type(p.get("reply")) is not int for p in polls)
                or [p["reply"] for p in polls] != REPLIES[mode]):
            raise SystemExit("Invalid lander poll history")
        seen.add(mode)
    if seen != REPLIES.keys():
        raise SystemExit("Missing lander history")
    return logs


def setup(client):
    for module, source in (("abci/src/app/tests/alignment", "supply"),
                           ("lander/src/runner/tests", "produce")):
        tests = client / "crates" / module
        tests.mkdir(exist_ok=True)
        with tests.with_suffix(".rs").open("a") as out:
            for name in ("exchange", source):
                shutil.copyfile(HERE / f"{name}.rs", tests / f"{name}.rs")
                out.write(f"\nmod {name};\n")
    prefix, = replay(client, "supply::export", None, ignored=True)
    (client / "crates/lander/supply.json").write_text(json.dumps(prefix))
    return prefix


def observe(client, prefix, model=None):
    output = lander(client, "produce", None if model is None else actions(model))
    polls = check_polls(observations(output, (client / "crates/lander").resolve()))
    (client / "crates/abci/supply.json").write_text(json.dumps([prefix, polls]))
    logs = replay(client, "supply::consume", None, ignored=True)
    return index([typed(rows, Row) for rows in logs], SCHEDULES)


def controls(logs):
    for trace in logs.values():
        for i, row in enumerate(trace):
            # Two consecutive busy polls can be identical.
            if not i or row != trace[i - 1]:
                yield trace[:i] + trace[i+1:]
            for field in ("head", "anchor", "cut", "included", "finalized", "proposed"):
                yield changed(trace, i, **{field: getattr(row, field) ^ 1})
            yield changed(trace, i, status=3 if row.status == 2 else 2)
            if row.peer:
                yield changed(trace, i, peer=3 - row.peer)
            if row.step == 12:
                yield changed(trace, i, held=0 if row.held else 1)
                for field in ("reads", "proofs", "sends", "result", "receipt", "latest", "checkpoint"):
                    yield changed(trace, i, **{field: getattr(row, field) ^ 1})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna proof availability and backpressure at {revision}", flush=True)
    model = index(tlc(jar, "Backpressure", module="SupplyTrace", row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        prefix = setup(client)
        native = observe(client, prefix)
        driven = observe(client, prefix, model)
    compare(jar, "Backpressure", "SupplyTrace", Row, model, driven, native, controls,
            args.traces, peer="ABCI/lander/ABCI", control_batch=80)


if __name__ == "__main__":
    main()
