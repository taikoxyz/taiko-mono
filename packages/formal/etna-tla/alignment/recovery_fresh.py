"""Follow a locked peer through a fresh proposal, delayed parts and a possible G1 switch."""

from collections import namedtuple
from itertools import product

from check import changed
from client import replay
from recovery_rounds import CONFIRM, check_boundary, run_comparison
from restart import typed
from wait import index as index_inputs

MODULE = "RecoveryFreshTrace"
SCENARIO = "RecoveryFresh"
Row = namedtuple("Row", "old selected route after stop step halted r0_votes r0_commits entered "
                        "built empty processed votes_x votes_y nil_votes commits_y nil_commits "
                        "lock_x lock_y valid_x valid_y wait_prevote wait_commit applied saved_a "
                        "nil_seen header_a superseded placeholder cold disk6 mixed_wait entered_two "
                        "prevoted_two prevote_two_x latest depth generation "
                        "unfinalized disk ready el45 el43 pending")
# With a placeholder, vary only whether A sees the proposal. There
# are no decided block parts to wait for. Stop 1 precedes the second
# round change, so only one of the three identical prefixes is necessary.
GRID = {(old, selected, route, after, stop)
        for old, selected, route, after, stop in product(range(2), range(2), range(9), CONFIRM, range(3))
        if (not selected or after > 2 or route in (0, 4))
        and (not stop or (selected and after > 2 and
                          (3 <= route <= 6 if stop == 1 else route >= 6)))}


def index(histories):
    logs = index_inputs(histories, GRID, inputs=lambda row: row[:5])
    for key, rows in logs.items():
        end = 18 if rows[0].selected else 14
        if tuple(r.step for r in rows) != tuple(range(1, end + 1)):
            raise SystemExit(f"Incomplete fresh proposal history for {key}")
    return logs


def observe(client, model=None):
    if model is not None and model.keys() != GRID:
        raise SystemExit("Missing fresh proposal inputs")
    cases = None if model is None else set(model)
    histories = replay(client, "restart::recovery_quorum::fresh", cases, ignored=True)
    return index(typed(rows, Row) for rows in histories)


def check_choices(logs):
    # No trust poll follows confirmation before step 11. The build sees G1 only
    # at the earliest cutoff. Later confirmations preserve the ballots.
    prefixes, outcomes = {}, {}
    for key, rows in logs.items():
        _, selected, route, after, stop = key
        kind = (route, bool(selected and after == 2))
        prefix = tuple(r[5:-9] for r in rows[:10])
        if prefixes.setdefault(kind, prefix) != prefix:
            raise SystemExit(f"Ballots diverged before the poll for {key}")
        outcome = tuple(r[5:-9] + r[-5:] for r in rows)
        if outcomes.setdefault((kind, selected, stop), outcome) != outcome:
            raise SystemExit(f"Different restart for equivalent L1 timing at {key}")
        if route >= 6:
            # All three match route 4 until B's precommit is delayed.
            # They diverge only after A starts its next proposal.
            for other, cut in ((4, 9), (6, 11)):
                if other == route:
                    continue
                prior = logs[key[0], selected, other, after, 0]
                if any(r[5:] != p[5:] for r, p in zip(rows[:cut], prior)):
                    raise SystemExit(f"Early effect of delayed vote for {key}")
            if stop == 2:
                active = logs[(*key[:4], 0)]
                if any(r[5:] != p[5:] for r, p in zip(rows[:12], active)):
                    raise SystemExit(f"Early effect of the parts poll for {key}")


def check_join(logs, forks, homes):
    check_choices(logs)
    for rows in logs.values():
        check_boundary(rows, forks, homes, recovered=rows[0].selected, last=14)


def controls(logs):
    for rows in logs.values():
        yield rows[:-1]
        after = rows[0].after
        yield changed(rows, after, depth=rows[after].depth ^ 1)
        for step, names in (
            (1, "latest r0_votes"), (2, "latest r0_commits lock_x valid_x"),
            (3, "generation"), (4, "entered built empty processed votes_y superseded"),
            (6, "processed votes_x votes_y nil_votes header_a placeholder"),
            (8, "commits_y nil_commits lock_x lock_y valid_x valid_y wait_prevote"),
            (10, "commits_y nil_commits wait_commit applied saved_a nil_seen cold disk6"),
            (10, "mixed_wait"), (11, "halted wait_commit"),
            (12, "header_a applied mixed_wait entered_two prevoted_two prevote_two_x wait_commit"),
            (13, "halted wait_commit applied saved_a nil_seen cold disk6 prevoted_two"), (14, "halted"),
            (15, "disk el45"), (16, "ready"), (17, "el43 pending"), (18, "disk"),
        ):
            if step <= len(rows):
                for name in names.split():
                    yield changed(rows, step - 1, **{name: getattr(rows[step - 1], name) ^ 1})


if __name__ == "__main__":
    run_comparison(__doc__, SCENARIO, MODULE, Row, index=index, observe=observe,
                   check_join=check_join, controls=controls, input_width=5)
