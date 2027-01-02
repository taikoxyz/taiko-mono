"""Restart all four G1 validators and their execution clients at three successive heights."""

import shutil
from collections import namedtuple
from contextlib import contextmanager
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, run, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from recovery_rollover import options
from reference import verify_contracts
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryJointTrace"
SCENARIO = "RecoveryJoint"
Row = namedtuple("Row", "max_lag loss6 loss7 el8 step generation landing disk anchor files restarted "
                        "latest safe finalized held waited info comet trusted confirmed")
NATIVE = {4: "native", 5: "native_sync"}
PLANS = {(lag, *plan) for lag in NATIVE
         for plan in ((0, 4, 0), (1, 0, 1), (2, 1, lag), (4, 3, 0))}


def index(histories, max_lag=None):
    expected = PLANS if max_lag is None else {p for p in PLANS if p[0] == max_lag}
    logs = index_inputs(histories, expected, inputs=lambda row: row[:4])
    for key, rows in logs.items():
        if tuple(row.step for row in rows) != tuple(range(14)):
            raise SystemExit(f"Incomplete joint restart history for {key}")
    return logs


def inputs(logs, max_lag):
    """Give each physical validator only ABCI file losses and the final EL lag."""
    return sorted(key[1:] for key in logs if key[0] == max_lag)


def controls(logs, outputs=Row._fields[4:]):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in outputs:
                changed = row._replace(**{field: getattr(row, field) ^ 1})
                yield rows[:i] + (changed,) + rows[i+1:]


FIXTURES = {
    "recovery_joint.rs": "lander/tests/formal_joint.rs",
    "recovery_catchup.rs": "lander/tests/support/formal_catchup.rs",
    "recovery_return.rs": "lander/tests/support/formal_return.rs",
    "recovery_bootstrap.rs": "lander/tests/support/formal_bootstrap.rs",
    "recovery_el.rs": "lander/tests/support/formal_el.rs",
    "commit.rs": "lander/tests/support/formal_commit.rs",
    "recovery_nodes.rs": "test-harness/src/formal_generation_nodes.rs",
    "recovery_peer.rs": "test-harness/src/formal_peer.rs",
}


def install(client):
    """Add private process handles to the archived test harness only."""
    crates = client / "crates"
    harness = crates / "test-harness/src/consensus.rs"
    for target in FIXTURES.values():
        if (crates / target).exists():
            raise SystemExit(f"Fixture path already in use at {target}")
    for name, target in FIXTURES.items():
        shutil.copyfile(HERE / name, crates / target)
    with harness.open("a") as out:
        out.write('\n#[path = "formal_generation_nodes.rs"]\nmod formal_generation_nodes;\n')


def sources():
    files = ("recovery_joint.py", *FIXTURES, MODULE + ".cfg", MODULE + ".tla",
             "check.py", "client.py", "devnet.py", "reference.py", "publication.py",
             "wait.py", "restart.py", "recovery_rollover.py")
    return {file: (HERE / file).read_bytes() for file in files}


def voters(output):
    """Keep actual signer sets separate from the deterministic height comparison."""
    signed = {}
    for line in output.splitlines():
        if not line.startswith("ETNA-VOTERS "):
            continue
        try:
            height, mask = map(int, line.split()[1:])
        except ValueError as exc:
            raise SystemExit(f"Malformed vote set {line}") from exc
        if height in signed or not 0 < mask < 16 or mask.bit_count() < 3:
            raise SystemExit(f"Invalid joint vote set {line}")
        signed[height] = mask
    if signed.keys() != {7, 8, 9}:
        raise SystemExit(f"Missing post-restart votes in {signed}")
    return signed


def observe(client, executable, pins, lag, model=None):
    test = NATIVE[lag] if model is None else "driven"
    schedule = None if model is None else inputs(model, lag)
    output = run_case(client, executable, pins, test, "ETNA_JOINT_INPUTS", schedule,
                      package="crates/lander")
    rows = parse(output, (client / "crates/lander").resolve(), Row)
    logs = index(rows, lag)
    # Native order is fixed in Rust. Reject a driven test that silently
    # ignored the assignment even if its unordered set of paths matches.
    expected = inputs(PLANS, lag)[::-1] if schedule is None else schedule
    assignment = [key[1:] for key in logs]
    if assignment != expected:
        raise SystemExit(f"Wrong {test} assignment {assignment}, expected {expected}")
    signed = voters(output)
    print(f"{test} voters after restart, low bit first in {assignment}: {signed}", flush=True)
    return logs


def check_roles(output, first):
    roles = [line for line in output.splitlines() if line.startswith("ETNA-ROLES ")]
    if roles != [f"ETNA-ROLES {first} {3-first}"]:
        raise SystemExit(f"Expected peer {first} to return and {3-first} to stop, saw {roles}")


@contextmanager
def network(revision, *, extend=None):
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        verify_contracts(client, revision)
        install(client)
        if extend is not None:
            extend(client)
        build_comet(client)
        executable = build_test(client, "lander", "formal_joint")
        for case in ("catchup::launch_order", "returned::l1_time"):
            if "1 passed" not in run([executable, "--exact", case], client):
                raise SystemExit(f"Missing fixture check {case}")
        yield client, executable, pins


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna joint G1 restart at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with network(revision) as (client, executable, pins):
        print("Two fresh networks per direction, four peer histories per network", flush=True)

        def pair(schedules=None):
            return index(rows for lag in NATIVE
                         for rows in observe(client, executable, pins, lag, schedules).values())

        native = pair()
        driven = pair(model)
    if sources() != start:
        raise SystemExit("Joint comparison inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 validators and Reth", control_batch=476, control_key=lambda rows: rows[0][:4])


if __name__ == "__main__":
    main()
