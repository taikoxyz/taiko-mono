"""Compare C's launch at a checkpoint equal to or ahead of its saved head."""

from collections import namedtuple
import json
import shutil

from check import HERE, tlc
from devnet import run_case
from publication import parse
import recovery_joint as joint
import recovery_offline as offline
from recovery_rollover import options
import recovery_roster as roster
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryKeyReturnTrace"
SCENARIO = "RecoveryKeyReturn"
Sample = namedtuple("Sample", "depth end step head settled receipts checkpoint tip active queued "
                    "disk stored selected latest info target matched route voters")
Row = namedtuple("Row", (*Sample._fields, "prevotes", "precommits"))
NATIVE = {(d, end): f"{case}_{roster.NATIVE[d]}" for d in (0, 1)
          for end, case in ((8, "equal"), (9, "ahead"))}


def index(histories):
    logs = index_inputs(histories, set(NATIVE), inputs=lambda row: row[:2])
    for plan, rows in logs.items():
        if [r.step for r in rows] != [0, 1, 2, 3]:
            raise SystemExit(f"Incomplete key return at {plan}")
    return logs


def controls(logs):
    yield from joint.controls(logs, Row._fields[2:])
    for plan, rows in logs.items():
        for other, trace in logs.items():
            if plan != other:
                yield tuple(r._replace(depth=plan[0], end=plan[1]) for r in trace)
        # Keep the same Info and final signers but transplant just one
        # trust or launch observation from the other landing.
        adjacent = logs[plan[0], 9 if plan[1] == 8 else 8]
        for i, field in ((2, "matched"), (3, "route")):
            changed = rows[i]._replace(**{field: getattr(adjacent[i], field)})
            yield rows[:i] + (changed,) + rows[i+1:]
        for i, row in enumerate(rows):
            for field in ("active", "queued", "selected", "voters", "prevotes"):
                if field == "prevotes" and i != 1:
                    continue
                masks = roster.SINGLES if field == "prevotes" else roster.PAIRS
                actual = getattr(row, field)
                if actual not in masks:
                    raise SystemExit(f"Invalid {field} at {plan}, phase {i}")
                for mask in masks:
                    if mask != actual:
                        yield rows[:i] + (row._replace(**{field: mask}),) + rows[i+1:]


def setup(client):
    offline.setup(client)
    support = client / "crates/lander/tests/support"
    target = support / "formal_key_return.rs"
    if target.exists():
        raise SystemExit(f"Fixture path already in use at {target}")
    shutil.copyfile(HERE / "recovery_key_return.rs", target)
    with (support / "formal_offline.rs").open("a") as out:
        out.write('\n#[path = "formal_key_return.rs"]\nmod key_return;\n')


def sources():
    files = ("recovery_key_return.py", "recovery_key_return.rs", MODULE + ".cfg", MODULE + ".tla")
    return {**offline.sources(), **{name: (HERE / name).read_bytes() for name in files}}


def observe(client, executable, pins, plan, *, driven=False):
    case = "driven" if driven else NATIVE[plan]
    name = f"views::roster::offline::key_return::{case}"
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS",
                      list(plan) if driven else None, package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Sample)
    if len(logs) != 1 or not logs[0] or any(row[:2] != plan for row in logs[0]):
        raise SystemExit(f"Expected one key return with inputs {plan}")
    roles = "3 2 1 0" if driven else "0 1 2 3"
    slot = int(roles.split()[2])
    votes = offline.wait_votes(output, slot, plan)
    markers = [s for s in output.splitlines()
               if s.startswith(("ETNA-WAIT", "ETNA-SYNC", "ETNA-HANDSHAKE", "ETNA-ROSTER"))]
    sync = [f"ETNA-SYNC {slot} {plan[1]+4} {initial} false" for initial in ("false", "true")]
    if (len(markers) != 3 or not markers[0].startswith("ETNA-WAIT ") or
            markers[1] not in sync or markers[2] != f"ETNA-ROSTER {roles}"):
        raise SystemExit(f"Unexpected wait, sync or validator assignment at {plan}")
    print(markers[1], flush=True)
    print(f"{name} {plan}, A/B/C/D = {roles}", flush=True)
    return tuple(Row(*r, *(votes if r.step == 1 else (0, 0))) for r in logs[0])


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 key return after a multi-block landing at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision, extend=setup) as args:
        native = index(observe(*args, plan) for plan in NATIVE)
        driven = index(observe(*args, plan, driven=True) for plan in sorted(model))
    if sources() != start:
        raise SystemExit("Key return comparison inputs changed during the run")
    if traces:
        for plan in sorted(driven):
            print(f"Driven {SCENARIO}", json.dumps(driven[plan], separators=(",", ":")))
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 returning signer", control_batch=80, control_key=lambda rows: rows[0][:2])


if __name__ == "__main__":
    main()
