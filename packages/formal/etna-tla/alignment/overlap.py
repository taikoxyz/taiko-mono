"""Compare overlapping landings and optional EL reconstruction on a disposable network."""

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
ArchiveRow = namedtuple("ArchiveRow", "mode step p c h blocks at calls head finalized")
# One row per decoded block, including the rival's prefix a second time.
ARCHIVES = {(c, *range(1, c + 4)) for c in (2, 3)}
SCHEDULES = {(c, 1, 2, 3) for c in (101, 105, 109, 110)}


def actions(model):
    return [model[key][0].mode for key in sorted(model)]


def observe(client, executable, pins, target, row_type, schedules, model=None):
    test = ("native_" if model is None else "driven_") + target
    args = None if model is None else actions(model)
    output = run_case(client, executable, pins, test, "ETNA_OVERLAP", args, package="crates/lander")
    return index(parse(output, (client / "crates/lander").resolve(), row_type), schedules)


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


def archive_controls(logs):
    for rows in logs.values():
        c = rows[0].mode
        # Discarding the duplicate bytes entirely would also omit their checks.
        yield rows[:c] + tuple(row._replace(step=i, p=c, blocks=4 - c)
                               for i, row in enumerate(rows[2 * c - 1:], c + 1))
        yield changed(rows, c, c=1)
        yield changed(rows, c, calls=c + 1)
        for i, row in enumerate(rows):
            for field in ArchiveRow._fields[2:]:
                if i == c and field in ("c", "calls"):
                    continue
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        yield changed(rows, head=3)
        yield tuple(row._replace(finalized=1) for row in rows)


def sources(reconstruct=False):
    files = ("overlap.py", "included.rs", "publication.py", "client.py", "devnet.py", "check.py", "restart.py")
    if reconstruct:
        files += ("ArchiveTrace.tla", "ArchiveTrace.cfg", "archive.rs", "collect.rs")
    else:
        files += ("PublicationTrace.tla", "PublicationTrace.cfg", "LanderStep.tla", "overlap.rs")
    snapshots = {name: (HERE / name).read_bytes() for name in files}
    if reconstruct:
        snapshots.update({"../" + path.name: path.read_bytes() for path in HERE.parent.glob("*.tla")})
    return snapshots


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local client Git revision")
    parser.add_argument("--traces", action="store_true", help="print native observations")
    parser.add_argument("--reconstruct", action="store_true",
                        help="replay local four-validator publications into a new EL")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna overlapping landings at {revision}", flush=True)
    jar = args.jar.resolve(strict=True)
    start = sources(args.reconstruct)
    if args.reconstruct:
        scenario, module, target = "Settlement", "ArchiveTrace", "archive"
        row_type, schedules, negative, peer = ArchiveRow, ARCHIVES, archive_controls, "fresh EL"
    else:
        scenario, module, target = "PublishedOverlap", "PublicationTrace", "overlap"
        row_type, schedules, negative, peer = Row, SCHEDULES, controls, "Anvil"
    model = index(tlc(jar, scenario, module=module, row_type=row_type), schedules)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        build_comet(client)
        tests = client / "crates/lander/tests"
        (tests / "formal").mkdir()
        shutil.copyfile(HERE / "included.rs", tests / "formal/included.rs")
        if args.reconstruct:
            shutil.copyfile(HERE / "collect.rs", tests / "formal/collect.rs")
        shutil.copyfile(HERE / (target + ".rs"), tests / f"formal_{target}.rs")
        executable = build_test(client, "lander", "formal_" + target)
        native = observe(client, executable, pins, target, row_type, schedules)
        driven = observe(client, executable, pins, target, row_type, schedules, model)
    if sources(args.reconstruct) != start:
        raise SystemExit("Overlap comparison inputs changed during the run")
    compare(jar, scenario, module, row_type, model, driven, native, negative, args.traces, peer=peer)


if __name__ == "__main__":
    main()
