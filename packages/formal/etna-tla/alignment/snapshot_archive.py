"""Resume finalized publications on a separate Reth copied at a nonzero checkpoint."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import overlap
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from restart import compare

# On probes, p and c are the candidate's parents at latest and finalized
# (zero if absent), h is the latest checkpoint, and at is the candidate.
# outcome is 1 for wait, 2 for absent, 3 for ready, 0 for the EL phase.
Row = namedtuple("Row", "mode step s rival p c h blocks at calls head finalized balance outcome")
# Each direction covers both p=s and p<s, with different competing heights.
EXPORT = {(2, 2), (1, 3)}
NATIVE = {(3, 3), (1, 2)}


def actions(model):
    return [(rows[0].s, rows[0].rival) for _, rows in sorted(model.items())]


def index(traces, expected):
    result = {}
    for rows in traces:
        if not rows:
            raise SystemExit("Empty snapshot history")
        s, rival = rows[0].s, rows[0].rival
        label = 10 * s + rival
        # Four probes, copy, optional rival replay and all of (1,4].
        count = 5 + (rival - 1 if s == 1 else 0) + 3
        if (s, rival) not in expected or label in result or len(rows) != count or any(
                row[:4] != (label, i, s, rival) for i, row in enumerate(rows, 1)):
            raise SystemExit(f"Invalid snapshot history {rows}")
        result[label] = rows
    if set(actions(result)) != expected:
        raise SystemExit(f"Missing snapshot inputs {expected - set(actions(result))}")
    return result


def controls(logs):
    for rows in logs.values():
        rival = rows[0].rival
        # Accept an unfinalized record or a covered non-endpoint.
        yield changed(rows, 0, outcome=3)
        yield changed(rows, 2, outcome=3)
        # Treat the full publication as a suffix. This drops all repeated headers.
        prefix = rows[:-3]
        yield prefix + tuple(row._replace(step=i, p=rival, blocks=4 - rival)
                             for i, row in enumerate(rows[rival - 4:], len(prefix) + 1))
        yield tuple(row._replace(finalized=rival) for row in rows)
        yield changed(rows, balance=246)
        for i, row in enumerate(rows):
            for field in Row._fields[4:]:
                value = getattr(row, field)
                yield changed(rows, i, **{field: value - 1 if value else 1})


def sources():
    files = ("SnapshotArchiveTrace.tla", "SnapshotArchiveTrace.cfg", "snapshot_el.rs",
             "snapshot_archive.rs", "snapshot_archive.py")
    return {**overlap.sources(True), **{name: (HERE / name).read_bytes() for name in files}}


def stage_snapshot(client):
    # Extend only the temporary test harness. Keep the node arguments, image,
    # Docker ownership and cleanup under the same controls as the genesis run.
    harness = client / "crates/test-harness/src"
    with (harness / "boot.rs").open("a") as out:
        out.write("\npub(crate) const SNAPSHOT_CMD: &str = RETH_CMD;\n")
    with (harness / "genesis.rs").open("a") as out:
        out.write('\n#[path = "snapshot_el.rs"]\nmod snapshot_el;\n')
    shutil.copyfile(HERE / "snapshot_el.rs", harness / "snapshot_el.rs")
    tests = client / "crates/lander/tests"
    (tests / "formal").mkdir()
    for name in ("included.rs", "collect.rs", "snapshot_archive.rs"):
        shutil.copyfile(HERE / name, tests / "formal" / name)
    target = tests / "formal_snapshot.rs"
    shutil.copyfile(HERE / "archive.rs", target)
    with target.open("a") as out:
        out.write('\n#[path = "formal/snapshot_archive.rs"]\nmod snapshot;\n')


def observe(client, executable, pins, model=None):
    test = "snapshot::native" if model is None else "snapshot::driven"
    args = None if model is None else actions(model)
    output = run_case(client, executable, pins, test, "ETNA_SNAPSHOT_INPUTS", args,
                      package="crates/lander")
    traces = parse(output, (client / "crates/lander").resolve(), Row)
    return index(traces, NATIVE if model is None else EXPORT)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna local snapshot reconstruction at {pin}", flush=True)
    start = sources()
    module = "SnapshotArchiveTrace"
    model = index(tlc(jar, "Settlement", module=module, row_type=Row), EXPORT)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        stage_snapshot(client)
        build_comet(client)
        executable = build_test(client, "lander", "formal_snapshot")
        native = observe(client, executable, pins)
        driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Snapshot comparison inputs changed during the run")
    compare(jar, "Settlement", module, Row, model, driven, native, controls,
            args.traces, peer="copied EL")


if __name__ == "__main__":
    main()
