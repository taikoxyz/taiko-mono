"""Check a pending decision across a retained or replaced unfinalized landing."""

import json
from collections import namedtuple

from check import HERE, run, tlc
from devnet import run_case
import recovery_joint as joint
import recovery_views as views
from recovery_rollover import options
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryBranchTrace"
SCENARIO = "RecoveryBranch"
Row = namedtuple("Row", ("laggers", "replace", "interrupt", "step", "slot", "view_step",
                        "l1_head", "l1_final", "first", "receipt", "pending", "settled",
                        *views.Row._fields[4:]))
NATIVE = {(count, replace, restart): f"views::branch::{split}{prefix}{path}"
          for count, split in enumerate(("", "split_"), start=1)
          for replace, path in enumerate(("keep", "replace"))
          for restart, prefix in enumerate(("", "restart_"))}


def index(histories):
    logs = index_inputs(histories, set(NATIVE), inputs=lambda r: r[:3])
    for plan, rows in logs.items():
        count, replace, restart = plan
        order = [(0, 0), (0, 1)] + [(1, 2)] * (3 + 2*replace)
        if count == 2:
            order.append((0, 2))  # B sees 5 before 6 is final.
        order.append((1, 1+count))
        order.extend((0, i) for i in range(1+count, 5+count+replace+2*restart))
        if [(r.step, r.slot, r.view_step) for r in rows] != [
                (i, *item) for i, item in enumerate(order)]:
            raise SystemExit(f"Incomplete or misplaced branch observations for {plan}")
    return logs


def controls(logs):
    return joint.controls(logs, Row._fields[3:])


def weave(output, live):
    """Keep both Inbox readings and the contemporaneous peer state at each L1 step."""
    try:
        raw, = (line.removeprefix("ETNA-SLOTS ") for line in output.splitlines()
                if line.startswith("ETNA-SLOTS "))
        slots = json.loads(raw)
        if not (type(slots) is list and all(
                type(r) is list and len(r) == 6 + len(views.Row._fields) and
                all(type(v) is int for v in r) for r in slots)):
            raise ValueError("expected six L1 fields and a full validator row")
    except (TypeError, ValueError) as error:
        raise SystemExit(f"Missing or malformed L1 samples: {error}") from error

    plan = live[0][:3]
    steps = [2] * (3 + 2*plan[1]) + [1+plan[0]]
    if [tuple(r[6:10]) for r in slots] != [(*plan, s) for s in steps]:
        raise SystemExit(f"Unexpected landing order or scenario for {plan}")
    combined = []
    cursor = 0
    for v in live:
        while cursor < len(slots) and slots[cursor][9] == v.step:
            r = slots[cursor]
            combined.append(Row(*r[6:9], len(combined), 1, r[9], *r[:6], *r[10:]))
            cursor += 1
        combined.append(Row(*v[:3], len(combined), 0, v.step, *([0]*6), *v[4:]))
    if cursor != len(slots):
        raise SystemExit(f"Missing peer step for {plan}")
    return tuple(combined)


def observe(client, executable, pins, plan, *, driven=False):
    name = "views::branch::driven" if driven else NATIVE[plan]
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS",
                      list(plan) if driven else None, package="crates/lander")
    live = views.history(output, client, name, plan, driven)
    return weave(output, live)


def sources():
    names = ("recovery_branch.py", "RecoveryReturnTrace.tla", MODULE + ".cfg", MODULE + ".tla")
    return {**views.sources(), **{name: (HERE / name).read_bytes() for name in names}}


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna pending decision across an L1 replacement at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision, extend=views.setup) as args:
        client, executable, _ = args
        if "1 passed" not in run([executable, "--exact", "views::branch::records_by_pin"], client):
            raise SystemExit("Missing branch record checks")
        native = index(observe(*args, p) for p in NATIVE)
        driven = index(observe(*args, p, driven=True) for p in sorted(model))
    if start != sources():
        raise SystemExit("Branch comparison inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 validators at the first landing slot",
            control_batch=130, control_key=lambda rows: rows[0][:3])


if __name__ == "__main__":
    main()
