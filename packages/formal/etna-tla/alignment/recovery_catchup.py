"""Compare ABCI trust and confirmed votes as a waiting G1 validator rejoins."""

from collections import namedtuple

from check import HERE, run, tlc
from devnet import run_case
from publication import parse
import recovery_joint as joint
from recovery_rollover import options
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryCatchupTrace"
SCENARIO = "RecoveryCatchup"
Row = namedtuple("Row", "release step tip landing disk anchor latest safe finalized held "
                        "waited info target trusted comet route confirmed voters")
NATIVE = {5: "catchup::native_one", 6: "catchup::native_two",
          8: "catchup::native_at_head", 9: "catchup::native_beyond_head"}


def index(histories):
    logs = index_inputs(histories, {(r,) for r in NATIVE}, inputs=lambda row: row[:1])
    for (release,), rows in logs.items():
        if tuple(row.step for row in rows) != tuple(range(release + 2)):
            raise SystemExit(f"Incomplete catch-up for release at {release}")
    return logs


def outcome(rows):
    release = rows[0].release
    return release, rows[release-1].safe


def grid(histories):
    # A match after the last Apply preserves safe=3. A match before
    # the last Apply makes safe=13. No other sampled field may vary.
    model = {}
    for rows in histories:
        if not rows or rows[0].release not in NATIVE or len(rows) != rows[0].release + 2:
            raise SystemExit("Invalid catch-up model schedule")
        key = outcome(rows)
        if key in model:
            raise SystemExit(f"Duplicate model history {key}")
        model[key] = rows
    if model.keys() != {(5, 9), (6, 10), (8, 12), (9, 3), (9, 13)}:
        raise SystemExit(f"Unexpected catch-up outcomes {sorted(model)}")
    late = model[9, 3]
    if late[:8] + (late[8]._replace(safe=13),) + late[9:] != model[9, 13]:
        raise SystemExit("Trust timing changed more than the first live safe tag")
    index(rows for key, rows in model.items() if key != (9, 3))
    return model


def select(model, actual):
    # The four inputs are fixed before the run. Use the observed tag only
    # to choose a complete exported history for the forward comparison.
    result = {}
    for key, rows in actual.items():
        if outcome(rows) not in model:
            raise SystemExit(f"Unexpected rejoin tag at {outcome(rows)}")
        result[key] = model[outcome(rows)]
    return result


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
    first = 2 if release in (5, 8) else 1
    if driven:
        first = 3 - first
    if roles != [f"ETNA-ROLES {first} {3-first}"]:
        raise SystemExit(f"Wrong physical validators in {name} at {release}: {roles}")
    controls = [line for line in output.splitlines() if line.startswith("ETNA-FCU ")]
    expected = ["ETNA-FCU 9 13 14", "ETNA-FCU 13 3 14"] if release == 9 else []
    if controls != expected:
        raise SystemExit(f"Unexpected controlled safe tags at {release}: {controls}")
    if controls:
        print(f"{name} controlled EL runs (match after, safe at 13, safe at 14): {controls}",
              flush=True)
    print(f"{name} at checkpoint {release}: peer {first} rejoins, peer {3-first} stops",
          flush=True)
    return logs[0]


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 catch-up at {revision}", flush=True)
    start = sources()
    model = grid(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision) as args:
        client, executable, _ = args
        if "1 passed" not in run([executable, "--exact", "catchup::launch_order"], client):
            raise SystemExit("Did not run the launcher log checks")
        native = index(observe(*args, r) for r in NATIVE)
        driven = index(observe(*args, r, driven=True) for r in sorted({r for r, _ in model}))
    if sources() != start:
        raise SystemExit("Catch-up inputs changed during the run")
    print("Rejoin safe tags (release, height)", "driven", sorted(map(outcome, driven.values())),
          "native", sorted(map(outcome, native.values())), flush=True)
    compare(jar, SCENARIO, MODULE, Row, select(model, driven), driven, native, controls, traces,
            peer="G1 app trust and successor commits")


if __name__ == "__main__":
    main()
