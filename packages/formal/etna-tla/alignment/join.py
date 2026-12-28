"""Compare StateSync's finalized prefix with an independently joining full node."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, decode, images, run_case
from restart import compare

MODULE = "JoinTrace"
SCENARIO = "StateSync"
Row = namedtuple("Row", "imported parent target event floor root height earliest published")
CASES = {
    (0, 0, 0): "origin",
    (1, 0, 1): "one",
    (2, 0, 2): "two",
    (3, 0, 3): "three",
    (2, 2, 10): "shallow",
    (8, 7, 10): "between",
    (10, 9, 10): "tip",
    (10, 11, 12): "older",
    (10, 0, 9): "ahead",
}
HELD = {
    (1, 0, 1): "held_one",
    (2, 0, 2): "held_two",
    (3, 0, 3): "held_three",
    (10, 9, 10): "held_tip",
    (0, 0, 10): "held_empty",
    (2, 2, 10): "held_shallow",
    (8, 7, 10): "held_between",
    (8, 8, 10): "held_linked",
}


def index(histories, *, halted=False):
    cases = HELD if halted else CASES
    logs = {}
    for rows in histories:
        if not rows or len({row[:3] for row in rows}) != 1:
            raise SystemExit("Empty or mixed full-node inputs")
        key = rows[0][:3]
        if key in logs or key not in cases:
            raise SystemExit(f"Unexpected or duplicate join {key}")
        logs[key] = tuple(rows)
    if logs.keys() != cases.keys():
        raise SystemExit(f"Missing full-node joins {cases.keys() - logs.keys()}")
    return logs


def controls(logs):
    bad = []
    for rows in logs.values():
        for i, row in enumerate(rows):
            bad.append(rows[:i] + rows[i+1:])
            bad.append(rows[:i] + (row,) + rows[i:])
            for field in ("event", "floor", "root", "height", "earliest", "published"):
                bad.append(changed(rows, i, **{field: getattr(row, field) + 1}))
        if rows[0].event == 1:
            bad.append(changed(rows, 0, floor=rows[-1].floor, root=rows[-1].root))
        if rows[0].event == 8:
            bad.append(changed(rows, 0, event=1))
            bad.append(changed(rows, 0, published=rows[0].imported))
            bad.append((rows[0], rows[2], *rows[2:]))
            bad.append(changed(rows, -5, height=rows[0].target))
        # A held tip goes directly from reopen to reauthentication.
        restart = -2 if rows[-2].event == 5 else -4
        bad.append(rows[:restart])
        if restart == -2:
            bad.append((*rows[:-1], rows[-2]._replace(event=6, height=1), rows[-1]))
        else:
            bad.append((*rows[:-3], rows[-2], rows[-3], rows[-1]))
        if rows[-1].root:
            bad.append(changed(rows, -1, earliest=1))
            bad.append(changed(rows, restart, published=rows[-1].root))
            bad.append(tuple(row if row.event < 5 else row._replace(root=0) for row in rows))
        elif rows[-1].target:
            bad.append(changed(rows, 0, root=rows[-1].target, height=rows[-1].target))
    if (8, 8, 10) in logs:
        # The same EL and tip can require different starts. Exchange only
        # the parent input while retaining a coherent alternative replay.
        for parent, other in ((7, 8), (8, 7)):
            bad.append(tuple(row._replace(parent=other) for row in logs[8, parent, 10]))
        linked = logs[8, 8, 10]
        bad.append(changed(linked, -3, height=8))  # Trusted just the imported root.
    return bad


def build(client):
    build_comet(client)
    tests = client / "bin/client/tests"
    shutil.copyfile(HERE / "join.rs", tests / "formal_join.rs")
    for name in ("join_commits.rs", "join_landing.rs", "validator_store.rs"):
        shutil.copyfile(HERE / name, tests / "support" / name)
    recovery = tests / "support/recovery"
    shutil.copyfile(HERE / "join_full.rs", recovery / "join_full.rs")
    # Reuse the full node and its start command in this disposable client fixture.
    with (recovery / "full_node.rs").open("a") as module:
        module.write('\n#[path = "join_full.rs"]\npub mod join_full;\n')
    executable = build_test(client, "taiko-client", "formal_join")
    for test in ("support::join_commits::requires_commit_order_hashes_and_the_successor",
                 "support::join_commits::requires_exact_terminal_commits",
                 "support::join_landing::rejects_wrong_historical_evidence",
                 "support::recovery::full_node::join_full::requires_a_new_session_pin",
                 "support::recovery::full_node::join_full::checks_both_genesis_inputs"):
        if "1 passed" not in run([executable, "--exact", test], client):
            raise SystemExit(f"Missing full-node check {test}")
    return executable


def observe(client, executable, pins, model=None, traces=False, *, halted=False):
    histories = []
    cases = HELD if halted else CASES
    driven = "held_from_model" if halted else "from_model"
    for key, name in cases.items():
        schedule = None if model is None else model[key][0][:3]
        test = name if schedule is None else driven
        output = run_case(client, executable, pins, test, "ETNA_JOIN", schedule,
                          package="bin/client")
        rows = decode(output, Row)
        if not rows or rows[0][:3] != key:
            raise SystemExit(f"Unexpected full-node inputs for {name}")
        if traces:
            print(name, *(line for line in output.splitlines() if line.startswith("joined ")),
                  flush=True)
        histories.append(rows)
    return index(histories, halted=halted)


def sources():
    files = [*HERE.parent.glob("*.tla"), *HERE.glob(f"{MODULE}.*"), HERE / "join.py",
             HERE / "join.rs", HERE / "join_commits.rs", HERE / "join_full.rs", HERE / "join_landing.rs",
             HERE / "validator_store.rs", HERE / "devnet.py", HERE / "client.py",
             HERE / "check.py", HERE / "restart.py"]
    return {path: path.read_bytes() for path in files}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local client and contract revision")
    parser.add_argument("--traces", action="store_true")
    parser.add_argument("--halted", action="store_true", help="hold the same tip across both starts")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    scenario = "HaltedJoin" if args.halted else SCENARIO
    print(f"Etna {scenario} full-node joins at {revision}", flush=True)
    jar = args.jar.resolve(strict=True)
    start = sources()
    model = index(tlc(jar, scenario, module=MODULE, row_type=Row), halted=args.halted)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client)
        driven = observe(client, executable, pins, model, args.traces, halted=args.halted)
        native = observe(client, executable, pins, traces=args.traces, halted=args.halted)
    if sources() != start:
        raise SystemExit("Full-node comparison inputs changed during the run")
    compare(jar, scenario, MODULE, Row, model, driven, native, controls, args.traces,
            peer="full node")


if __name__ == "__main__":
    main()
