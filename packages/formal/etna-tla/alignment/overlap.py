"""Replay a competing landing on disposable Anvil with the lander and the Inbox."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import index, stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from restart import compare

# The mode is the competitor's target height. Each test starts with its own Inbox.
Row = namedtuple("Row", "mode step start p h blocks txs blobs cuts checkpoint proofs sends result parent")
SCHEDULES = {(c, 1, 2, 3) for c in (101, 105, 109, 110)}


def actions(model):
    return [model[key][0].mode for key in sorted(model)]


def observe(client, executable, pins, model=None):
    test = "native_overlap" if model is None else "driven_overlap"
    args = None if model is None else actions(model)
    output = run_case(client, executable, pins, test, "ETNA_OVERLAP", args, package="crates/lander")
    return index(parse(output, (client / "crates/lander").resolve(), Row), SCHEDULES)


def controls(logs):
    for rows in logs.values():
        yield rows[:1] + rows[2:]
        for i, row in enumerate(rows):
            for field in Row._fields[2:]:
                if field == "parent" and i == 2:
                    # A later landing links to the rival. A complete rival
                    # landing has no second record at the same height.
                    yield changed(rows, i, parent=100 if row.mode < 110 else 110)
                else:
                    yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        if rows[0].mode < 110:
            n = 110 - rows[0].mode
            yield changed(rows, p=rows[0].mode, blocks=n, txs=2 * n,
                          blobs=1 if n <= 7 else 2, cuts=n - 1)
        else:
            yield changed(rows, sends=1, result=3)


def sources():
    files = ("PublicationTrace.tla", "PublicationTrace.cfg", "LanderStep.tla", "overlap.rs", "overlap.py",
             "publication.py", "client.py", "devnet.py", "check.py", "restart.py")
    return {name: (HERE / name).read_bytes() for name in files}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local client Git revision")
    parser.add_argument("--traces", action="store_true", help="print native observations")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna overlapping landings at {revision}", flush=True)
    jar = args.jar.resolve(strict=True)
    start = sources()
    scenario = "PublishedOverlap"
    module = "PublicationTrace"
    model = index(tlc(jar, scenario, module=module, row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        build_comet(client)
        shutil.copyfile(HERE / "overlap.rs", client / "crates/lander/tests/formal_overlap.rs")
        executable = build_test(client, "lander", "formal_overlap")
        native = observe(client, executable, pins)
        driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Overlap comparison inputs changed during the run")
    compare(jar, scenario, module, Row, model, driven, native, controls, args.traces, peer="Anvil")


if __name__ == "__main__":
    main()
