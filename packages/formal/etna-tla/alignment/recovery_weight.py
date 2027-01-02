"""Compare the same two delayed readers at four of six and five of seven units of power."""

from collections import namedtuple
import shutil

from check import HERE, tlc
from devnet import run_case
from publication import parse
import recovery_joint as joint
from recovery_rollover import options
import recovery_views as views
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryWeightTrace"
SCENARIO = "RecoveryWeight"
Sample = namedtuple("Sample", "heavy replace step l1_head l1_final first receipt pending settled "
                              "view_a view_b tip app_a app_b stored_a stored_b c_power d_power total")
Row = namedtuple("Row", (*Sample._fields, "prevotes9"))
NATIVE = {(n, r): f"views::weight::{kind}_{path}" for n, kind in ((2, "equal"), (3, "over"))
          for r, path in enumerate(("keep", "replace"))}
FIXTURES = {"recovery_weight_setup.rs": "formal_weight_setup.rs",
            "recovery_weight.rs": "formal_weight.rs"}


def index(histories):
    logs = index_inputs(histories, set(NATIVE), inputs=lambda r: r[:2])
    for plan, rows in logs.items():
        if [r.step for r in rows] != list(range(5 + 2*plan[1])):
            raise SystemExit(f"Missing or extra weighted observation for {plan}")
    return logs


def controls(logs):
    return joint.controls(logs, Row._fields[2:])


def registration_window(path):
    # Only the fresh G0 test network needs time to approve at 2 and register at 3.
    call = "start_validators(tmp.path(), &apps, &key_dirs, &genesis.chain_id, 250)?"
    text = path.read_text()
    if text.count(call) != 1:
        raise SystemExit("Check the archived G0 launcher before changing the registration interval")
    path.write_text(text.replace(call, call.replace("250", "2000")))


def setup(client):
    views.setup(client)
    registration_window(client / "crates/test-harness/src/consensus.rs")
    tests = client / "crates/lander/tests"
    for source, name in FIXTURES.items():
        target = tests / "support" / name
        if target.exists():
            raise SystemExit(f"Fixture path already in use at {target}")
        shutil.copyfile(HERE / source, target)
    with (tests / "formal_joint.rs").open("a") as out:
        out.write('\n#[path = "support/formal_weight_setup.rs"]\nmod weight_setup;\n')
    with (tests / "support/formal_views.rs").open("a") as out:
        out.write('\n#[path = "formal_weight.rs"]\nmod weight;\n')


def sources():
    files = ("recovery_weight.py", *FIXTURES, "RecoveryReturnTrace.tla",
             MODULE + ".cfg", MODULE + ".tla")
    return {**views.sources(), **{name: (HERE / name).read_bytes() for name in files}}


def observe(client, executable, pins, plan, *, driven=False):
    name = "views::weight::driven" if driven else NATIVE[plan]
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS",
                      list(plan) if driven else None, package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Sample)
    if len(logs) != 1 or not logs[0] or any(r[:2] != plan for r in logs[0]):
        raise SystemExit(f"Expected a single weighted history for {plan}")
    actor = 2 if driven else 1
    joint.check_roles(output, actor)
    evidence = views.ballots(output, actor, 2, heavy=plan[0])
    print(f"{name} {plan}, A={actor} B={3-actor}, "
          f"(round, yes, nil, precommit, seen, carried) {evidence}", flush=True)
    # The stopped WALs give the actual prevotes in the round of the
    # committed block. Earlier rows have no decision to look up yet.
    return tuple(Row(*r, evidence[9][1] if r.tip >= 9 else 0) for r in logs[0])


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 candidate voting across an L1 replacement at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision, extend=setup) as args:
        native = index(observe(*args, p) for p in NATIVE)
        driven = index(observe(*args, p, driven=True) for p in sorted(model))
    if sources() != start:
        raise SystemExit("Weighted comparison inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 candidate voting power", control_batch=133,
            control_key=lambda rows: rows[0][:2])


if __name__ == "__main__":
    main()
