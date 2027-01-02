"""Compare prompt and late relay of a signed precommit at a live committee change."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import devnet
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from restart import compare

MODULE = "DeliveryTrace"
SCENARIO = "Delivery"
DRIVEN = {(h, s, d) for h, s in ((138, 4), (139, 0)) for d in (0, 1)}
NATIVE = {(138, 5, 0): "candidate", (139, 1, 0): "fallback",
          (138, 5, 1): "candidate_direct", (139, 1, 1): "fallback_direct"}
Row = namedtuple("Row", "height sender direct stage tip checkpoint signing following weight "
                        "signed released canonical counted ballot charged live")


def index(histories, expected=DRIVEN):
    logs = {}
    for rows in histories:
        if [row.stage for row in rows] != [1, 2, 3, 4]:
            raise SystemExit(f"Incomplete online delivery history {rows}")
        key = rows[0][:3]
        if key in logs or any(row[:3] != key for row in rows):
            raise SystemExit(f"Mixed or repeated delivery schedule {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Expected {expected}, observed {logs.keys()}")
    return logs


def members(height):
    return 0b111100 if height == 138 else 0b001111


def group(histories):
    paths = {key: {} for key in DRIVEN}
    for rows in histories:
        if not rows or rows[0][:3] not in paths:
            raise SystemExit(f"Unexpected delivery history {rows}")
        key = rows[0][:3]
        index([rows], {key})
        ballot = rows[1].ballot
        if ballot in paths[key]:
            raise SystemExit(f"Ambiguous successor at {key} with ballot {ballot}")
        paths[key][ballot] = rows
    for (height, sender, direct), outcomes in paths.items():
        full = members(height)
        # Each signing set has four equal voters. Three or four suffice.
        expected = {full ^ (1 << sender)}
        if direct:
            expected = {full} | {full ^ (1 << i) for i in range(6) if full & (1 << i)}
        if outcomes.keys() != expected:
            raise SystemExit(f"Expected ballots {expected}, got {outcomes.keys()}")
    return paths


def select(paths, actual):
    if paths.keys() != actual.keys():
        raise SystemExit("Incomplete delivery schedules")
    selected = {}
    for key, rows in actual.items():
        # Only the sealed signer set can select a model path. All derived
        # values, including the counter reset, must match that path.
        ballot = rows[1].ballot
        if ballot not in paths[key]:
            raise SystemExit(f"Unexpected ballot {ballot} at {key}")
        selected[key] = paths[key][ballot]
    return selected


def require_contrast(driven, native):
    for height in (138, 139):
        if not any(direct and rows[1].counted for (h, _, direct), rows in
                   {**driven, **native}.items() if h == height):
            raise SystemExit(f"No positive control included the departing vote at {height}")


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            for name, value in zip(Row._fields, row):
                yield changed(rows, i, **{name: value - 1 if value else 1})
        # A signature that arrives late must not rewrite either read of the successor.
        if not rows[0].direct:
            for start in (2, 1):
                yield rows[:start] + tuple(
                    r._replace(counted=1, ballot=members(r.height), charged=0, live=0)
                    for r in rows[start:])


def stage_delay(client):
    # Supply a Node option in the temporary launcher only. The CometBFT
    # dependency, original reactor and client state machines remain intact.
    launcher = client / "tools/etna-comet"
    path = launcher / "start.go"
    before = path.read_text()
    call = "cfg.DefaultDBProvider, node.DefaultMetricsProvider(config.Instrumentation), logger)"
    if before.count(call) != 1:
        raise SystemExit("Unrecognized Etna node construction")
    shutil.copyfile(HERE / "testdata/delivery.go", launcher / "delivery.go")
    path.write_text(before.replace(call, call[:-1] + ", delayAtHandover(config.RootDir))"))


def sources():
    paths = [HERE / "testdata/delivery.go", HERE / "delivery.py", HERE / "devnet.py",
             HERE / "client.py", HERE / "check.py", HERE / "restart.py"]
    return {**devnet.sources(MODULE), **{p: p.read_bytes() for p in paths}}


def observe(client, executable, pins, model=None):
    cases = NATIVE if model is None else sorted(model)
    logs = {}
    for key in cases:
        test = NATIVE[key] if model is None else "driven"
        output = devnet.run_case(client, executable, pins, f"takeover::delivery::{test}",
                                 "ETNA_DELIVERY", None if model is None else key)
        logs.update(index([devnet.decode(output, Row)], {key}))
    return logs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna online vote delivery at {revision}", flush=True)
    start = sources()
    model = group(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = devnet.images(client)
        stage_delay(client)
        executable = devnet.build(client)
        driven = observe(client, executable, pins, model)
        native = observe(client, executable, pins)
    if sources() != start:
        raise SystemExit("Delivery inputs changed during comparison")
    require_contrast(driven, native)
    compare(jar, SCENARIO, MODULE, Row, select(model, driven), driven, native, controls, args.traces,
            peer="online handover")


if __name__ == "__main__":
    main()
