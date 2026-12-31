"""Compare a validator's return with and without replacement of an unfinalized landing."""

from collections import namedtuple

from check import HERE, tlc
from devnet import run_case
from publication import parse
import recovery_joint as joint
from recovery_rollover import options
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryReturnTrace"
SCENARIO = "RecoveryReturn"
Row = namedtuple("Row", "replace step latest finalized first receipt pending checkpoint "
                        "tip app anchor target trusted comet route confirmed voters")
NATIVE = {0: "returned::native_keep", 1: "returned::native_replace"}


def index(histories):
    logs = index_inputs(histories, {(r,) for r in NATIVE}, inputs=lambda row: row[:1])
    for (replace,), rows in logs.items():
        if tuple(row.step for row in rows) != tuple(range(7 + replace)):
            raise SystemExit(f"Incomplete L1 return history for {replace}")
    return logs


def controls(logs):
    return joint.controls(logs, Row._fields[1:])


def sources():
    files = ("recovery_return.py", MODULE + ".cfg", MODULE + ".tla")
    return {**joint.sources(), **{file: (HERE / file).read_bytes() for file in files}}


def observe(client, executable, pins, replace, *, driven=False):
    name = "returned::driven" if driven else NATIVE[replace]
    choice = [replace] if driven else None
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS", choice,
                      package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Row)
    if len(logs) != 1 or not logs[0] or logs[0][0].replace != replace:
        raise SystemExit(f"Expected one return history with replacement={replace}")
    actor = 2 - replace if driven else 1 + replace
    joint.check_roles(output, actor)
    print(f"{name} replacement={replace}, peer {actor} returns, peer {3-actor} stops",
          flush=True)
    return logs[0]


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 return across L1 replacement at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision) as args:
        native = index(observe(*args, r) for r in NATIVE)
        driven = index(observe(*args, r, driven=True) for (r,) in sorted(model))
    if sources() != start:
        raise SystemExit("Return inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 launcher and canonical L1")


if __name__ == "__main__":
    main()
