"""Check a fallback key returning after the old pair commits another block."""

from collections import namedtuple
import json
import shutil

from check import HERE, run, tlc
from devnet import run_case
from publication import parse
import recovery_joint as joint
from recovery_rollover import options
import recovery_roster as roster
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryOfflineTrace"
SCENARIO = "RecoveryOffline"
Sample = namedtuple("Sample", "depth timing step phase head settled receipts checkpoint tip "
                    "signing active queued voters prior disk anchor selected latest info target route "
                    "open_anchor open_keys")
Row = namedtuple("Row", (*Sample._fields, "prevotes", "precommits", "replayed"))
NATIVE = {(depth, timing): f"{case}_{name}" for depth, name in roster.NATIVE.items()
          for timing, case in enumerate(("early", "late", "short", "miss"))}
EARLY = (0, 1, 2, 4, 5, 6, 7)
LATE = (0, 1, 2, 3, 4, 5, 7)


def index(histories):
    logs = index_inputs(histories, set(NATIVE), inputs=lambda row: row[:2])
    for plan, rows in logs.items():
        phases = EARLY if plan[1] == 0 else LATE
        if [(r.step, r.phase) for r in rows] != list(enumerate(phases)):
            raise SystemExit(f"Incomplete offline schedule {plan}")
    return logs


def controls(logs):
    yield from joint.controls(logs, Row._fields[2:])
    # Different outages can still produce the same votes for block 11.
    for plan in logs:
        for source, rows in logs.items():
            if source != plan:
                yield tuple(row._replace(depth=plan[0], timing=plan[1]) for row in rows)
    for rows in logs.values():
        for i, row in enumerate(rows):
            if row.phase == 5:
                # Preserve Info and all votes, change only the handshake replay.
                other = row._replace(replayed=0 if row.replayed else 9)
                yield rows[:i] + (other,) + rows[i+1:]
            for name in ("signing", "active", "queued", "voters", "prior", "selected", "open_keys", "prevotes"):
                actual = getattr(row, name)
                if ((name == "prevotes" and actual == 0) or
                        (name == "open_keys" and row.phase != 4) or
                        (name == "prior" and row.tip == 8)):
                    continue
                choices = roster.SINGLES if name == "prevotes" else roster.PAIRS
                if actual not in choices:
                    raise SystemExit(f"Invalid {name} at step {i}")
                for mask in choices:
                    if actual != mask:
                        yield rows[:i] + (row._replace(**{name: mask}),) + rows[i+1:]


def setup(client):
    roster.setup(client)
    support = client / "crates/lander/tests/support"
    target = support / "formal_offline.rs"
    if target.exists():
        raise SystemExit(f"Fixture path already in use at {target}")
    shutil.copyfile(HERE / "recovery_offline.rs", target)
    with (support / "formal_roster.rs").open("a") as out:
        out.write('\n#[path = "formal_offline.rs"]\nmod offline;\n')


def sources():
    files = ("recovery_offline.py", "recovery_offline.rs", MODULE + ".cfg", MODULE + ".tla")
    return {**roster.sources(), **{name: (HERE / name).read_bytes() for name in files}}


def wait_votes(output, away, plan):
    """Check two readings on each live peer, preserving the observed logical vote masks."""
    markers = [s for s in output.splitlines() if s.startswith("ETNA-WAIT")]
    if plan[0] == 2 or plan[1] == 0:
        if markers:
            raise SystemExit(f"Unexpected wait at {plan}")
        return 0, 0
    if len(markers) != 1 or not markers[0].startswith("ETNA-WAIT "):
        raise SystemExit(f"Missing or duplicate wait at {plan}")
    try:
        readings = json.loads(markers[0].removeprefix("ETNA-WAIT "))
    except ValueError as error:
        raise SystemExit(f"Malformed wait at {plan}") from error
    if (not isinstance(readings, list) or len(readings) != 2 or
            any(not isinstance(group, list) or len(group) != 3 for group in readings)):
        raise SystemExit(f"Expected two readings on three peers at {plan}")
    peers = set(range(4)) - {away}
    for group in readings:
        if (any(not isinstance(r, list) or len(r) != 5 or
                any(type(x) is not int or x < 0 for x in r) for r in group) or
                {r[0] for r in group} != peers):
            raise SystemExit(f"Missing live peer or invalid vote record at {plan}")
    views = {tuple(r[1:]) for group in readings for r in group}
    if len(views) != 1:
        raise SystemExit(f"Unstable vote evidence at {plan}")
    (height, _, prevotes, precommits), = views
    if height != 11 or prevotes != (8, 1)[plan[0]] or precommits:
        raise SystemExit(f"Unexpected vote evidence at {plan}")
    print(markers[0], flush=True)
    return prevotes, precommits


def observe(client, executable, pins, plan, *, driven=False):
    case = "driven" if driven else NATIVE[plan]
    name = f"views::roster::offline::{case}"
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS",
                      list(plan) if driven else None, package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Sample)
    if len(logs) != 1 or not logs[0] or any(row[:2] != plan for row in logs[0]):
        raise SystemExit(f"Expected one offline history with inputs {plan}")
    roles = "3 2 1 0" if driven else "0 1 2 3"
    away = int(roles.split()[2])
    votes = wait_votes(output, away, plan)
    markers = [s for s in output.splitlines()
               if s.startswith(("ETNA-WAIT", "ETNA-SYNC", "ETNA-HANDSHAKE", "ETNA-ROSTER"))]
    tip = 10 if plan[1] == 0 else 11
    catchup = [f"ETNA-SYNC {away} {tip} {initial} false" for initial in ("false", "true")]
    if (len(markers) != 3 + int(bool(votes[0])) or markers[-3] not in catchup or
            markers[-1] != f"ETNA-ROSTER {roles}"):
        raise SystemExit(f"Unexpected sync or validator assignment at {plan}")
    # Cross-check the handshake against two independent pre-launch reads.
    # Both Comet stores match the newest app file, even if Info reports less.
    opened = [r for r in logs[0] if r.phase == 4]
    if len(opened) != 1 or not 8 <= opened[0].info <= opened[0].disk <= 9:
        raise SystemExit(f"Expected one reopened app at {plan}")
    info, saved = opened[0].info, opened[0].disk
    prefix, _, applied = markers[-2].rpartition(" ")
    if (prefix != f"ETNA-HANDSHAKE {away} {info} {saved} {saved}" or
            applied != (str(saved) if info < saved else "0")):
        raise SystemExit(f"Handshake disagrees with the reopened app at {plan}")
    print(*markers[-3:-1], sep="\n", flush=True)
    print(f"{name} {plan}, A/B/C/D = {roles}", flush=True)
    return tuple(Row(*r, *(votes if r.phase == 3 else (0, 0)),
                     int(applied) if r.phase == 5 else 0) for r in logs[0])


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 offline validator during a fallback change at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision, extend=setup) as args:
        client, executable, _ = args
        for case in ("views::replay::handshake_order", "views::replay::saved_handshake_order"):
            if "1 passed" not in run([executable, "--exact", case], client):
                raise SystemExit(f"Missing handshake check {case}")
        native = index(observe(*args, plan) for plan in NATIVE)
        driven = index(observe(*args, plan, driven=True) for plan in sorted(model))
    if sources() != start:
        raise SystemExit("Offline comparison inputs changed during the run")
    if traces:
        for plan in sorted(driven):
            print(f"Driven {SCENARIO}", json.dumps(driven[plan], separators=(",", ":")))
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 offline validator", control_batch=120, control_key=lambda rows: rows[0][:2])


if __name__ == "__main__":
    main()
