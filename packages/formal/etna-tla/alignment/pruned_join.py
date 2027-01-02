"""Check a nonvoting Etna join with one stopped, pruned and restarted validator."""

import argparse
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, decode, images, run_case
from restart import compare

SCENARIO = "HaltedJoin"
MODULE = "PrunedJoinTrace"
SUITE = "support::recovery::full_node::join_full::resume_chain::pruned_join::"
Row = namedtuple("Row", "root offset event height base mask meta commit first floor target")
EXPORT = {(3, 1), (4, 2)}
NATIVE = {(3, 2): "below_successor", (4, 1): "below_checkpoint"}


def index(histories, expected):
    result = {}
    for rows in histories:
        keys = {row[:2] for row in rows}
        if len(rows) != 11 or len(keys) != 1:
            raise SystemExit("Incomplete or mixed pruned join")
        key, = keys
        if key in result or key not in expected:
            raise SystemExit(f"Unexpected or duplicate pruned join {key}")
        result[key] = tuple(rows)
    if result.keys() != expected:
        raise SystemExit(f"Missing pruned join inputs {expected - result.keys()}")
    return result


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            for field in Row._fields[2:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
            if row.mask == 7:
                yield changed(rows, i, mask=15)
            if row.event == 6:
                yield changed(rows, i, first=row.base)
                yield changed(rows, i, target=row.height)


def build_helper(client):
    launcher = client / "tools/etna-comet"
    helper = "pruned_join_test.go"
    shutil.copyfile(HERE / "testdata" / helper, launcher / helper)
    out = client / "bin/client/formal-prune.test"
    run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false", "-o", str(out), helper],
        launcher, env={**os.environ, "GOWORK": "off", "GOPROXY": "off"}, timeout=300)


def build(client):
    build_comet(client)
    build_helper(client)
    tests = client / "bin/client/tests"
    shutil.copyfile(HERE / "join.rs", tests / "formal_pruned_join.rs")
    for name in ("join_commits.rs", "join_landing.rs", "validator_store.rs"):
        shutil.copyfile(HERE / name, tests / "support" / name)
    recovery = tests / "support/recovery"
    for parent, child in (("full_node", "join_full"), ("join_full", "resume_chain"),
                          ("resume_chain", "pruned_join")):
        shutil.copyfile(HERE / f"{child}.rs", recovery / f"{child}.rs")
        with (recovery / f"{parent}.rs").open("a") as out:
            out.write(f'\n#[path = "{child}.rs"]\npub mod {child};\n')
    return build_test(client, "taiko-client", "formal_pruned_join")


def observe(client, executable, pins, model=None):
    expected = NATIVE.keys() if model is None else model.keys()
    logs = []
    for key in sorted(expected):
        schedule = None if model is None else key
        test = NATIVE[key] if model is None else "driven"
        output = run_case(client, executable, pins, SUITE + test, "ETNA_JOIN", schedule,
                          package="bin/client")
        rows = decode(output, Row)
        if rows[0][:2] != key:
            raise SystemExit(f"Unexpected pruned join {key}")
        logs.append(rows)
    return index(logs, expected)


def sources():
    paths = [*HERE.parent.glob("*.tla"), *HERE.glob(f"{MODULE}.*"),
             *(HERE / name for name in ("join.rs", "join_full.rs", "join_commits.rs",
                                         "join_landing.rs", "validator_store.rs", "resume_chain.rs",
                                         "pruned_join.rs", "testdata/pruned_join_test.go",
                                         "pruned_join.py", "devnet.py", "client.py", "check.py",
                                         "restart.py"))]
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
    print(f"Etna pruned join at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row), EXPORT)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client)
        driven = observe(client, executable, pins, model)
        native = observe(client, executable, pins)
    if sources() != start:
        raise SystemExit("Pruned join input changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="pruned peer join")


if __name__ == "__main__":
    main()
