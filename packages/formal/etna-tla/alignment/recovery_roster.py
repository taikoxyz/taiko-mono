"""Compare fallback identities when zero, one or both pending updates disappear."""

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

MODULE = "RecoveryRosterTrace"
SCENARIO = "RecoveryRoster"
Row = namedtuple("Row", "depth step head settled slots receipts pending finalized checkpoint tip "
                        "anchor signing active queued voters prior added removed")
NATIVE = dict(enumerate(("keep", "replace_one", "replace_two")))
FIXTURES = {"recovery_roster.rs": "formal_roster.rs",
            "recovery_roster_l1.rs": "formal_roster_l1.rs"}
SINGLES = (1, 2, 4, 8)
PAIRS = (3, 5, 6, 9, 10, 12)


def index(histories):
    logs = index_inputs(histories, {(d,) for d in NATIVE}, inputs=lambda r: r[:1])
    for (depth,), rows in logs.items():
        if [r.step for r in rows] != list(range(7 + int(depth != 0))):
            raise SystemExit(f"Incomplete membership history at depth {depth}")
    return logs


def controls(logs):
    yield from joint.controls(logs, Row._fields[1:])
    # Also substitute every different set of the same size to catch
    # comparisons based only on the number of voters or updates.
    for rows in logs.values():
        for i, row in enumerate(rows):
            for field in ("pending", "finalized", "anchor", "signing", "active", "queued",
                          "voters", "prior", "added", "removed"):
                actual = getattr(row, field)
                if field == "prior" and row.tip == 8:
                    continue
                options = PAIRS
                if field in ("added", "removed"):
                    if actual == 0:
                        continue
                    if actual in SINGLES:
                        options = SINGLES
                if actual not in options:
                    raise SystemExit(f"Unexpected keys in {field} at {row.step}")
                for other in options:
                    if actual != other:
                        yield rows[:i] + (row._replace(**{field: other}),) + rows[i+1:]


def setup(client):
    views.setup(client)
    support = client / "crates/lander/tests/support"
    for source, name in FIXTURES.items():
        target = support / name
        if target.exists():
            raise SystemExit(f"Fixture path already in use at {target}")
        shutil.copyfile(HERE / source, target)
    with (support / "formal_views.rs").open("a") as out:
        out.write('\n#[path = "formal_roster.rs"]\nmod roster;\n')


def sources():
    files = ("recovery_roster.py", *FIXTURES, MODULE + ".cfg", MODULE + ".tla")
    return {**views.sources(), **{name: (HERE / name).read_bytes() for name in files}}


def check_reopens(output, rows, slot, reopen):
    events = [s for s in output.splitlines() if s.startswith(("ETNA-SYNC", "ETNA-REOPEN"))]
    if not reopen:
        if events:
            raise SystemExit("Unexpected restart in the uninterrupted run")
        return
    handover = [r for r in rows if r.tip in (9, 10)]
    if len(events) != 4 or [r.tip for r in handover] != [9, 10]:
        raise SystemExit(f"Expected one restart at 9 and one at 10, got {events}")
    for r, sync, report in zip(handover, events[::2], events[1::2], strict=True):
        # Comet may finish syncing before the first read. Only the last
        # status has to expose H+1, even if both already reported height H.
        if sync not in (f"ETNA-SYNC {slot} {r.tip} true false",
                        f"ETNA-SYNC {slot} {r.tip} false false"):
            raise SystemExit(f"Unexpected sync report at {r.tip}: {sync}")
        expected = (f"ETNA-REOPEN {slot} {r.tip} {r.tip} {r.checkpoint} "
                    f"{r.signing} {r.active} {r.queued} 1")
        if report != expected:
            raise SystemExit(f"Expected {expected}, got {report}")
    print(*events, sep="\n", flush=True)


def observe(client, executable, pins, depth, *, driven=False, reopen=False):
    case = "driven" if driven else NATIVE[depth]
    name = f"views::roster::{'reopen_' if reopen else ''}{case}"
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS",
                      [depth] if driven else None, package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Row)
    if len(logs) != 1 or not logs[0] or any(r.depth != depth for r in logs[0]):
        raise SystemExit(f"Expected one membership history with depth {depth}")
    roles = "3 2 1 0" if driven else "0 1 2 3"
    if [s for s in output.splitlines() if s.startswith("ETNA-ROSTER ")] != [f"ETNA-ROSTER {roles}"]:
        raise SystemExit("Missing or inconsistent mapping from roles to validators")
    check_reopens(output, logs[0], roles.split()[2], reopen)
    print(f"{name} depth={depth}, A/B/C/D = {roles}, final voters {logs[0][-1].voters}", flush=True)
    return logs[0]


def paired(client, executable, pins, depth, *, driven=False):
    # Compare the whole history, including the successor's LastCommit.
    # A clean restart at a fixed tip must preserve this projection.
    args = client, executable, pins, depth
    original = observe(*args, driven=driven)
    restarted = observe(*args, driven=driven, reopen=True)
    if restarted != original:
        raise SystemExit(f"Restart changed history at depth {depth}\n"
                         f"Continuous {original}\nRestarted {restarted}")
    return original


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 fallback membership across two pending updates at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision, extend=setup) as args:
        native = index(paired(*args, d) for d in NATIVE)
        driven = index(paired(*args, d, driven=True) for (d,) in sorted(model))
    if sources() != start:
        raise SystemExit("Membership comparison inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 fallback membership", control_batch=144,
            control_key=lambda rows: rows[0][:1])


if __name__ == "__main__":
    main()
