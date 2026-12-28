"""Follow one signed precommit through a fixed outage and two full stake stores."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import delivery
import devnet
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from restart import compare

MODULE = "ChargeTrace"
SCENARIO = "MissReturn"
DRIVEN = {(4, 0), (4, 1)}
NATIVE = {(5, 0): "held", (5, 1): "prompt"}
Row = namedtuple("Row", ("node", "direct", "stage", "receipt", *devnet.Penalty._fields))
STEPS = tuple((h, s) for h in devnet.PENALTY_HEIGHTS for s in ((1, 2) if h == 227 else (0,)))


def schedule(rows, expected):
    if tuple((row.height, row.stage) for row in rows) != STEPS:
        raise SystemExit("Missing or reordered charge observations")
    key = rows[0][:2]
    if key not in expected or any(row[:2] != key for row in rows) or rows[2].missed not in (0, 1):
        raise SystemExit(f"Mixed or unknown charge schedule {key}")
    return key


def index(histories, expected):
    logs = {}
    for rows in histories:
        key = schedule(rows, expected)
        if key in logs:
            raise SystemExit(f"Repeated charge schedule {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing charge schedules {expected - logs.keys()}")
    return logs


def group(histories):
    paths = {key: {} for key in DRIVEN}
    for rows in histories:
        key = schedule(rows, DRIVEN)
        missed = rows[2].missed
        if missed in paths[key]:
            raise SystemExit(f"Duplicate charge outcome for {key}")
        paths[key][missed] = rows
    for key, outcomes in paths.items():
        if outcomes.keys() != ({0, 1} if key[1] else {1}):
            raise SystemExit(f"Incomplete or impossible charge outcomes for {key}")
    return paths


def select(paths, actual):
    if actual.keys() != paths.keys():
        raise SystemExit("Missing charge input")
    chosen = {}
    for key, rows in actual.items():
        # Only the successor's inclusion decision selects a model path.
        missed = rows[2].missed
        if missed not in paths[key]:
            raise SystemExit(f"Unexpected first vote for {key}")
        chosen[key] = paths[key][missed]
    return chosen


def require_contrast(driven, native):
    if not any(direct and not rows[2].missed
               for (_, direct), rows in {**driven, **native}.items()):
        raise SystemExit("No prompt relay counted in the successor")


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            if row.height in {227, 256, 257, 258, 270, 384, 386}:
                for field, value in zip(Row._fields, row):
                    yield changed(rows, i, **{field: value ^ 1})
        # A release of the queued vote cannot rewrite the recorded parent.
        yield tuple(r._replace(missed=1-r.missed, bit=1-r.bit) if r.stage == 2 else r
                    for r in rows)


def observe(client, executable, pins, model=None):
    cases = NATIVE if model is None else sorted(model)
    logs = {}
    for key in cases:
        test = NATIVE[key] if model is None else "driven"
        output = devnet.run_case(client, executable, pins, f"takeover::penalty::charge::{test}",
                                 "ETNA_CHARGE_INPUTS", None if model is None else key)
        logs.update(index([devnet.decode(output, Row)], {key}))
    return logs


def sources():
    paths = (HERE / "charge.py", HERE / "PenaltyTrace.tla")
    return {**delivery.sources(), **devnet.sources(MODULE), **{p: p.read_bytes() for p in paths}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna precommit delivery and stake release at {revision}", flush=True)
    start = sources()
    model = group(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = devnet.images(client)
        delivery.stage_delay(client)
        executable = devnet.build(client)
        driven = observe(client, executable, pins, model)
        native = observe(client, executable, pins)
    if sources() != start:
        raise SystemExit("Delivery and charge inputs changed during comparison")
    require_contrast(driven, native)
    compare(jar, SCENARIO, MODULE, Row, select(model, driven), driven, native, controls, args.traces,
            peer="precommit and stake stores", control_batch=48)


if __name__ == "__main__":
    main()
