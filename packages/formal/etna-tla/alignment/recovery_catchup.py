"""Compare ABCI trust and confirmed votes as a waiting G1 validator rejoins."""

from collections import namedtuple

from check import HERE, tlc
from devnet import run_case
from publication import parse
import recovery_joint as joint
from recovery_rollover import options
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryCatchupTrace"
SCENARIO = "RecoveryCatchup"
Row = namedtuple("Row", "release step tip landing disk anchor latest safe finalized held "
                        "waited info trusted comet confirmed voters")
NATIVE = {5: "catchup::native_one", 6: "catchup::native_two"}


def index(histories):
    logs = index_inputs(histories, {(r,) for r in NATIVE}, inputs=lambda row: row[:1])
    for (release,), rows in logs.items():
        if tuple(row.step for row in rows) != tuple(range(release + 2)):
            raise SystemExit(f"Incomplete catch-up for release at {release}")
    return logs


def controls(logs):
    return joint.controls(logs, Row._fields[1:])


def sources():
    files = ("recovery_catchup.py", MODULE + ".cfg", MODULE + ".tla")
    return {**joint.sources(), **{file: (HERE / file).read_bytes() for file in files}}


def observe(client, executable, pins, release, *, driven=False):
    name = "catchup::driven" if driven else NATIVE[release]
    schedule = [release] if driven else None
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS", schedule,
                      package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Row)
    if len(logs) != 1 or not logs[0] or logs[0][0].release != release:
        raise SystemExit(f"Expected exactly one catch-up at checkpoint {release}")
    roles = [line for line in output.splitlines() if line.startswith("ETNA-ROLES ")]
    first = release - 4 if driven else 7 - release
    if roles != [f"ETNA-ROLES {first} {3-first}"]:
        raise SystemExit(f"Wrong physical validators in {name} at {release}: {roles}")
    print(f"{name} at checkpoint {release}: peer {first} rejoins, peer {3-first} stops",
          flush=True)
    return logs[0]


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 catch-up at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision) as args:
        native = index(observe(*args, r) for r in NATIVE)
        driven = index(observe(*args, r, driven=True) for (r,) in sorted(model))
    if sources() != start:
        raise SystemExit("Catch-up inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 app trust and successor commits")


if __name__ == "__main__":
    main()
