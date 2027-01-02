"""Follow a round-zero lock through a sibling replacement and a round-one proposal."""

import argparse
from collections import namedtuple
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory

import recovery_quorum
import recovery_reorg
from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import compare, stock_consensus, typed
from wait import index as index_inputs

MODULE = "RecoveryRoundsTrace"
SCENARIO = "RecoveryRounds"
Row = namedtuple("Row", "old a b c route after step halted r0_votes r0_nil_votes r0_commits "
                        "r0_nil_commits lock0 valid0 round1 proposal1 pol0 processed1 votes1 "
                        "commits1 lock1 applied saved_a saved_b saved_c valid1 latest depth generation "
                        "unfinalized disk ready el45 el43 pending")
# C must be present to repropose. Withhold the proposal from A only
# when A will still be running at its round-one proposal timeout.
CONFIRM = (2, 4, 6, 8, 10)
GRID = {(old, a, b, c, route, after)
        for old, a, b, c, route, after in product(range(2), range(5), range(5), range(1, 5),
                                                  range(2), CONFIRM)
        if (not route or a > 1) and all(after <= 2 * (cut + 1) for cut in (a, b, c))}
GRID.update((old, 5, 5, 5, route, after)
            for old, route, after in product(range(2), range(2), CONFIRM))


def index(histories):
    logs = index_inputs(histories, GRID, inputs=lambda row: row[:6])
    for key, rows in logs.items():
        end = 11 if key[1] == 5 else 15
        if tuple(r.step for r in rows) != tuple(range(1, end + 1)):
            raise SystemExit(f"Incomplete round transition for {key}")
    return logs


def observe(client, model=None):
    if model is not None and model.keys() != GRID:
        raise SystemExit("Missing recovery round inputs")
    logs = []
    # Keep each Cargo invocation within the runner's timeout. Both
    # halves generate their inputs in Rust when no schedule is supplied.
    for early, test in ((True, "rounds"), (False, "later_rounds")):
        cases = None if model is None else {k for k in model if (k[-1] == 2) == early}
        logs.extend(replay(client, f"restart::recovery_quorum::{test}", cases, ignored=True))
    return index(typed(rows, Row) for rows in logs)


def projections(jar):
    def export(trace):
        return trace.index(tlc(jar, trace.SCENARIO, module=trace.MODULE, row_type=trace.Row))

    # The first G1 decision is supplied in both experiments. The old
    # persisted heads determine what remains canonical until FinalizeBlock.
    homes = {}
    for rows in export(recovery_quorum).values():
        if len(rows) == 12:
            applied = rows[7].applied
            suffix = tuple(row[-5:] for row in rows[8:])
            if homes.setdefault(applied, suffix) != suffix:
                raise SystemExit(f"Inconsistent G1 startup for mask {applied}")
    if homes.keys() != set(range(8)):
        raise SystemExit("Missing old-head combination in RecoveryQuorum")
    return export(recovery_reorg), homes


def check_ballots(logs):
    # Hold all three polls and the proposal route fixed. Only the L1
    # observations may change with the orphan or confirmation timing.
    groups = {}
    for key, rows in logs.items():
        ballots = tuple(r[6:26] + r[-5:] for r in rows)
        if groups.setdefault(key[1:5], ballots) != ballots:
            raise SystemExit(f"Ballots changed with the L1 timing for {key}")


def check_boundary(rows, forks, homes, *, recovered, last):
    key = rows[0][:rows[0]._fields.index("step")]
    fork = forks[2, 2 * rows[0].old, 2 * int(recovered)]
    expected = tuple((r.era, r.depth, r.generation, int(r.depth == 0)) for r in fork[:3])
    if any(r[-9:-5] != expected[0 if r.step == 1 else 1 if r.step <= r.after else 2]
           for r in rows):
        raise SystemExit(f"Different L1 views in RecoveryReorg for {key}")
    if recovered and tuple(r[-5:] for r in rows[last:]) != homes.get(rows[last - 1].applied):
        raise SystemExit(f"Different G1 restart in RecoveryQuorum for {key}")


def check_join(logs, forks, homes):
    check_ballots(logs)
    for rows in logs.values():
        check_boundary(rows, forks, homes, recovered=rows[0].a != 5, last=11)


def controls(logs):
    for rows in logs.values():
        yield rows[:-1]
        confirmed = rows[0].after
        yield changed(rows, confirmed, depth=rows[confirmed].depth ^ 1)
        # Only one event or peer changes. Keep the block and all later
        # observations fixed, including the final checkpoint.
        for step, fields in (
            (1, "r0_votes r0_nil_votes latest unfinalized"),
            (2, "r0_commits r0_nil_commits lock0 valid0 latest depth"),
            (3, "halted generation unfinalized"),
            (4, "round1 proposal1 pol0 processed1 votes1"),
            (5, "halted"),
            (6, "proposal1 pol0 processed1 votes1"),
            (7, "halted"),
            (8, "lock0 valid0 valid1 commits1 lock1"),
            (9, "halted"),
            (10, "applied lock1 saved_a saved_b saved_c"),
            (11, "halted"),
            (12, "el45 disk"), (13, "ready"), (14, "el43 pending"), (15, "disk"),
        ):
            if step <= len(rows):
                for name in fields.split():
                    yield changed(rows, step - 1, **{name: getattr(rows[step - 1], name) ^ 1})
        # Substitute every signer for C's first sufficient set. Both sets
        # verify for X. The wrong one must fail even as a consistent suffix.
        if rows[9].commits1 == 7 and rows[9].saved_c == 5:
            yield rows[:9] + tuple(r._replace(saved_c=7) for r in rows[9:])


def run_comparison(description, scenario, module, row_type, *, index, observe,
                   check_join, controls, input_width):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    model = index(tlc(jar, scenario, module=module, row_type=row_type))
    forks, homes = projections(jar)
    check_join(model, forks, homes)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        stock = stock_consensus(client / "tools/etna-comet", "--build-wire",
                                str(client / "crates/abci/etna-wire.test"))
        print(f"Etna ABCI at {revision} with {stock['module']}", flush=True)
        native = observe(client)
        check_join(native, forks, homes)
        driven = observe(client, model)
        check_join(driven, forks, homes)
    compare(jar, scenario, module, row_type, model, driven, native, controls, args.traces,
            peer="three ABCI apps + CometBFT", control_batch=72,
            control_key=lambda rows: rows[0][:input_width])


def main():
    run_comparison(__doc__, SCENARIO, MODULE, Row, index=index, observe=observe,
                   check_join=check_join, controls=controls, input_width=6)


if __name__ == "__main__":
    main()
