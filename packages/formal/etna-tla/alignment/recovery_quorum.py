"""Compare one recovery across three validators with separate ABCI stores and FilePVs."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import recovery_reorg
from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import compare, stock_consensus, typed
from wait import index as index_inputs

MODULE = "RecoveryQuorumTrace"
SCENARIO = "RecoveryQuorum"
Row = namedtuple("Row", "profile a b c route step halted prevotes shared_votes vote_qc "
                        "precommits shared_commits commit_qc applied a_votes a_commits a_nil "
                        "saved_a saved_b saved_c disk ready el45 el43 pending")
# A has already published the proposal and prevoted before G1. Cut 0
# therefore belongs only to peers. Hold back votes only at a sending cut.
GRID = {(profile, a, b, c, hold)
        for profile in (1, 2) for a in range(1, 4) for b in range(4) for c in range(4)
        for hold in (0, 1) if not hold or {a, b, c} & {1, 2}}
GRID.update((profile, 4, 4, 4, 0) for profile in (1, 2))
# Routes 2, 3 and 4 delay only B to A. A must still be listening when
# the selected phase runs. B and C both get the chance to precommit.
GRID.update((profile, a, b, c, route)
            for profile in (1, 2) for a in (2, 3) for b in (2, 3) for c in (2, 3)
            for route in (2, 3, 4) if route == 2 or a == 3)
# Route 0 and the other five precommit orders cover every live receiver set.
GRID.update((profile, a, b, c, order)
            for profile in (1, 2) for a in (2, 3) for b in (2, 3) for c in (2, 3)
            for order in range(5, 10))

# Reuse eight deliveries with each possible generation on the orphan.
# A poll cut of four selects a sibling without a recovery.
REPLACEMENTS = {
    (profile, *delivery, old)
    for profile in (1, 2) for old in (0, 1)
    for delivery in ((4, 4, 4, 0), (3, 3, 3, 0), (3, 3, 3, 9), (3, 2, 2, 2),
                     (3, 2, 2, 4), (1, 0, 0, 0), (2, 1, 0, 1), (1, 2, 2, 0))
}
View = namedtuple("View", "latest depth generation pending")


def index(histories):
    logs = index_inputs(histories, GRID, inputs=lambda row: row[:5])
    for key, rows in logs.items():
        end = 8 if key[1] == 4 else 12
        if tuple(r.step for r in rows) != tuple(range(1, end + 1)):
            raise SystemExit(f"Incomplete recovery quorum barriers for {key}")
    return logs


def observe(client, model=None):
    if model is not None and model.keys() != GRID:
        raise SystemExit("Missing recovery quorum schedules")
    cases = None if model is None else model.keys()
    logs = replay(client, "restart::recovery_quorum::replay", cases, ignored=True)
    return index(typed(rows, Row) for rows in logs)


def match_replacements(histories, forks, model):
    """Check the finality boundary and the entire vote history on each side of it."""
    result = {}
    for old, samples, rows in histories:
        try:
            votes = typed(rows, Row)
            views = typed(samples, View)
        except TypeError as error:
            raise SystemExit(f"Malformed replacement observation: {error}") from error
        plan = votes[0][:5]
        key = (*plan, old)
        if type(old) is not int or key not in REPLACEMENTS or key in result:
            raise SystemExit(f"Unexpected or duplicate replacement {key}")
        # Plans 0 and 2 keep the common checkpoint. In plan 2 the
        # recovery is in child one. Neither plan changes again.
        fork = forks[2, 2 * old, 0 if plan[1] == 4 else 2]
        expected = tuple(View(r.era, r.depth, r.generation, int(r.depth == 0)) for r in fork[:3])
        if len(views) != 3 or views != expected or votes != model[plan]:
            raise SystemExit(f"Replacement disagrees with the fork or quorum trace for {key}")
        result[key] = views
    if result.keys() != REPLACEMENTS:
        raise SystemExit(f"Missing replacements {REPLACEMENTS - result.keys()}")
    return result


def replacements(jar, client, model, traces):
    r = recovery_reorg
    forks = r.index(tlc(jar, r.SCENARIO, module=r.MODULE, row_type=r.Row))
    for source, cases in (("native", None), ("driven", REPLACEMENTS)):
        runs = replay(client, "restart::recovery_quorum::replace_children", cases, ignored=True)
        views = match_replacements(runs, forks, model)
        count = sum(len(model[k[:-1]]) for k in views)
        print(f"RecoveryQuorum {source}: {len(views)} replacements, "
              f"{sum(map(len, views.values()))} L1 views, {count} repeated quorum observations")
        if traces:
            for key, samples in sorted(views.items()):
                for i, view in enumerate(samples, 1):
                    print("Replacement", source, *key, i, *view)


def controls(logs):
    for rows in logs.values():
        yield rows[:-1]
        for i, fields in (
            (0, ("prevotes",)), (1, ("halted",)), (2, ("prevotes",)), (3, ("halted",)),
            (4, ("shared_votes", "vote_qc", "precommits", "a_votes")), (5, ("halted",)),
            (6, ("shared_commits", "commit_qc", "applied", "a_commits", "a_nil",
                 "saved_a", "saved_b", "saved_c")),
            (7, ("halted", "applied")),
        ):
            for field in fields:
                yield changed(rows, i, **{field: getattr(rows[i], field) ^ 1})
        # An equal number of signatures can carry different power. A
        # different recipient also matters even when one app still commits.
        for i, field in ((4, "shared_votes"), (6, "shared_commits"), (6, "applied")):
            mask = getattr(rows[i], field)
            if mask not in (0, 7):
                rotated = ((mask << 1) & 7) | (mask >> 2)
                yield changed(rows, i, **{field: rotated})
        # Swap two valid signer sets for the same block throughout the
        # suffix. The block and the collector's votes alone cannot tell.
        if rows[0].profile == 2 and rows[6].shared_commits == 7:
            other = {name: getattr(rows[6], name) ^ 1 for name in ("saved_b", "saved_c")
                     if getattr(rows[6], name) in (6, 7)}
            if other:
                yield rows[:6] + tuple(row._replace(**other) for row in rows[6:])
        if len(rows) == 12:
            # Separate the retained G0 head from the G1 app and distinguish
            # EL fork choice in FinalizeBlock from the ABCI Commit.
            for i, fields in ((8, ("ready", "el45")), (9, ("ready", "el45")),
                              (10, ("el43", "pending")), (11, ("el43", "pending"))):
                for field in fields:
                    yield changed(rows, i, **{field: getattr(rows[i], field) ^ 1})
            yield changed(rows, 8, disk=45)
            yield changed(rows, 10, disk=43)
            yield changed(rows, 11, disk=42)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        stock = stock_consensus(client / "tools/etna-comet", "--build-wire",
                                str(client / "crates/abci/etna-wire.test"))
        print(f"Etna ABCI at {revision} with {stock['module']}", flush=True)
        native = observe(client)
        driven = observe(client, model)
        replacements(jar, client, model, args.traces)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="three ABCI apps + CometBFT", control_batch=120, control_key=lambda rows: rows[0][:5])


if __name__ == "__main__":
    main()
