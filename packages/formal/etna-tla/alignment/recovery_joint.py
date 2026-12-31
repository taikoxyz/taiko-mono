"""Restart all four G1 validators and their execution clients at three successive heights."""

import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from recovery_rollover import options
from reference import verify_contracts
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryJointTrace"
SCENARIO = "RecoveryJoint"
Row = namedtuple("Row", "loss6 loss7 el8 step generation landing disk anchor files restarted "
                        "latest safe finalized held info comet trusted confirmed")
PLANS = {(0, 4, 0), (1, 0, 1), (2, 1, 4), (4, 3, 0)}


def index(histories):
    logs = index_inputs(histories, PLANS, inputs=lambda row: row[:3])
    for key, rows in logs.items():
        if tuple(row.step for row in rows) != tuple(range(14)):
            raise SystemExit(f"Incomplete joint restart history for {key}")
    return logs


def inputs(logs):
    """Give each physical validator only ABCI file losses and the final EL lag."""
    return sorted(logs)


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[3:]:
                changed = row._replace(**{field: getattr(row, field) ^ 1})
                yield rows[:i] + (changed,) + rows[i+1:]


FIXTURES = {
    "recovery_joint.rs": "lander/tests/formal_joint.rs",
    "recovery_bootstrap.rs": "lander/tests/support/formal_bootstrap.rs",
    "recovery_el.rs": "lander/tests/support/formal_el.rs",
    "commit.rs": "lander/tests/support/formal_commit.rs",
    "recovery_nodes.rs": "test-harness/src/formal_generation_nodes.rs",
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


def observe(client, executable, pins, model=None):
    test = "native" if model is None else "driven"
    schedule = None if model is None else inputs(model)
    output = run_case(client, executable, pins, test, "ETNA_JOINT_INPUTS", schedule,
                      package="crates/lander")
    rows = parse(output, (client / "crates/lander").resolve(), Row)
    logs = index(rows)
    # Native order is fixed in Rust. Reject a driven test that silently
    # ignored the assignment even if its unordered set of paths matches.
    expected = sorted(PLANS, reverse=True) if schedule is None else schedule
    if list(logs) != expected:
        raise SystemExit(f"Wrong {test} assignment {list(logs)}, expected {expected}")
    signed = voters(output)
    print(f"{test} voters after restart, low bit first in {list(logs)}: {signed}", flush=True)
    return logs


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna joint G1 restart at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        verify_contracts(client, revision)
        install(client)
        build_comet(client)
        executable = build_test(client, "lander", "formal_joint")
        native = observe(client, executable, pins)
        driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Joint comparison inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="four G1 validators and Reth")


if __name__ == "__main__":
    main()
