"""Follow two new landings and a full-node restart across the pruning boundary."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, decode, images, run_case
from restart import compare


SCENARIO = "FullNodeResume"
MODULE = "ResumeChainTrace"
Row = namedtuple("Row", "root gap late event height included finalized matched "
                        "earliest floor retained published")
# Root, distance of the intermediate landing below the stopped head, and
# whether to withhold finality of the second landing until after replay.
EXPORTED = {(3, 1, 0), (4, 0, 1)}
NATIVE = {(3, 1, 0): "below_early", (3, 1, 1): "below_late",
          (4, 0, 0): "at_head_early", (4, 0, 1): "at_head_late"}
SUITE = "support::recovery::full_node::join_full::resume_chain::"


def index(histories, *, native=False):
    expected = NATIVE.keys() if native else EXPORTED
    result = {}
    for rows in histories:
        if not rows or len({row[:3] for row in rows}) != 1:
            raise SystemExit("Empty or mixed resume inputs")
        key = rows[0][:3]
        if key in result or key not in expected:
            raise SystemExit(f"Unexpected or duplicate resume {key}")
        result[key] = tuple(rows)
    if result.keys() != expected:
        raise SystemExit(f"Missing resume schedules {expected - result.keys()}")
    return result


def controls(logs):
    for rows in logs.values():
        yield tuple(row._replace(late=1 - row.late) for row in rows)
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            if row.event == 4:
                yield changed(rows, i, published=row.root)
            if row.event == 6:
                yield changed(rows, i, matched=row.included)
            if row.event == 8:
                yield changed(rows, i, earliest=row.floor)
                yield changed(rows, i, floor=row.root)
            for field in Row._fields[3:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})


def build(client):
    build_comet(client)
    tests = client / "bin/client/tests"
    shutil.copyfile(HERE / "join.rs", tests / "formal_resume_chain.rs")
    for name in ("join_commits.rs", "join_landing.rs", "validator_store.rs"):
        shutil.copyfile(HERE / name, tests / "support" / name)
    recovery = tests / "support/recovery"
    for name in ("join_full.rs", "resume_chain.rs"):
        shutil.copyfile(HERE / name, recovery / name)
    # Keep access to the original full-node launcher and the join fixture's
    # private checks local to the disposable integration test.
    for parent, child in (("full_node", "join_full"), ("join_full", "resume_chain")):
        with (recovery / f"{parent}.rs").open("a") as module:
            module.write(f'\n#[path = "{child}.rs"]\npub mod {child};\n')
    return build_test(client, "taiko-client", "formal_resume_chain")


def observe(client, executable, pins, model=None):
    logs = []
    for key in sorted(NATIVE if model is None else model):
        schedule = None if model is None else model[key][0][:3]
        test = NATIVE[key] if schedule is None else "from_model"
        output = run_case(client, executable, pins, SUITE + test, "ETNA_JOIN", schedule,
                          package="bin/client")
        rows = decode(output, Row)
        if not rows or rows[0][:3] != key:
            raise SystemExit(f"Unexpected resume inputs for {test}")
        logs.append(rows)
    return index(logs, native=model is None)


def sources():
    paths = [*HERE.parent.glob("*.tla"), *HERE.glob(f"{MODULE}.*"),
             *(HERE / f for f in ("join.rs", "join_full.rs", "join_commits.rs", "join_landing.rs",
                                  "validator_store.rs", "resume_chain.rs", "resume_chain.py",
                                  "devnet.py", "client.py", "check.py", "restart.py"))]
    return {path: path.read_bytes() for path in paths}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna {SCENARIO} retained history at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client)
        driven = observe(client, executable, pins, model)
        native = observe(client, executable, pins)
    if sources() != start:
        raise SystemExit("Resume comparison inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="full node", control_batch=90)


if __name__ == "__main__":
    main()
