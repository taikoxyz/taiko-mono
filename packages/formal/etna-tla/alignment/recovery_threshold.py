"""Follow one L1 stake threshold update through anchoring and the first vote with new power."""

from collections import namedtuple
import shutil

from check import HERE, tlc
from devnet import run_case
from publication import parse
import recovery_joint as joint
from recovery_rollover import options
import recovery_views as views
import recovery_weight as weight
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryThresholdTrace"
SCENARIO = "RecoveryThreshold"
Sample = namedtuple("Sample", "mode replace step l1_head l1_final first pending finalized "
                              "checkpoint view_a b_online tip app_a stored_a anchor "
                              "signing active queued reason")
Row = namedtuple("Row", (*Sample._fields, "prevotes11"))
NATIVE = {(mode, r): f"views::threshold::{value}_{branch}"
          for mode, value in enumerate(("lower", "raise", "force"), 1)
          for r, branch in enumerate(("keep", "replace"))}
FIXTURES = {"recovery_threshold_l1.rs": "formal_threshold_l1.rs",
            "recovery_threshold.rs": "formal_threshold.rs"}


def index(histories):
    logs = index_inputs(histories, set(NATIVE), inputs=lambda row: row[:2])
    for (mode, replace), rows in logs.items():
        if [r.step for r in rows] != list(range(7 + replace)):
            raise SystemExit(f"Incomplete threshold history for {mode}, {replace}")
    return logs


def controls(logs):
    return joint.controls(logs, Row._fields[2:])


def setup(client):
    weight.setup(client)
    support = client / "crates/lander/tests/support"
    for source, name in FIXTURES.items():
        target = support / name
        if target.exists():
            raise SystemExit(f"Fixture path already in use at {target}")
        shutil.copyfile(HERE / source, target)
    with (support / "formal_views.rs").open("a") as out:
        out.write('\n#[path = "formal_threshold.rs"]\nmod threshold;\n')


def sources():
    files = ("recovery_threshold.py", *FIXTURES, MODULE + ".cfg", MODULE + ".tla")
    return {**weight.sources(), **{name: (HERE / name).read_bytes() for name in files}}


def observe(client, executable, pins, plan, *, driven=False):
    mode, replace = plan
    name = "views::threshold::driven" if driven else NATIVE[plan]
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS",
                      list(plan) if driven else None, package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Sample)
    if len(logs) != 1 or not logs[0] or any(r[:2] != plan for r in logs[0]):
        raise SystemExit(f"Expected one threshold history for {plan}")
    actor = 2 if driven else 1
    joint.check_roles(output, actor)
    evidence = views.ballots(output, actor, 0, heavy=3, fallback11=mode in (2, 3) and replace == 0)
    print(f"{name} {plan}, A={actor} B={3-actor}, "
          f"(round, yes, nil, precommit, seen, carried) {evidence}", flush=True)
    return tuple(Row(*r, evidence[11][1] if r.tip >= 11 else 0) for r in logs[0])


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 L1 stake threshold and voting at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision, extend=setup) as args:
        native = index(observe(*args, r) for r in NATIVE)
        driven = index(observe(*args, r, driven=True) for r in sorted(model))
    if sources() != start:
        raise SystemExit("Threshold comparison inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 threshold handover", control_batch=133,
            control_key=lambda rows: rows[0][:2])


if __name__ == "__main__":
    main()
