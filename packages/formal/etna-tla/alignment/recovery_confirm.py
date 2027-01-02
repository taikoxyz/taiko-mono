"""Follow A's round-one precommit into the next block on the selected G0 branch."""

import argparse
from collections import namedtuple
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory

import recovery_fresh as fresh
from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import compare, stock_consensus, typed
from wait import index as index_inputs

MODULE = "RecoveryConfirmTrace"
SCENARIO = "RecoveryConfirm"
Row = namedtuple("Row", "old route after arrival step signed seen_a seen_b seen_c delivered "
                        "memory prepare embedded processed process prevotes precommits applied "
                        "decided confirmed seen7 reopened miss anchor")
GRID = set(product(range(2), (0, 4, 5, 7, 8), (2, 10), range(3)))


def index(histories):
    logs = index_inputs(histories, GRID, inputs=lambda row: row[:4])
    for key, rows in logs.items():
        if tuple(r.step for r in rows) != tuple(range(1, 10)):
            raise SystemExit(f"Incomplete successor comparison for {key}")
    return logs


def parent(key):
    old, route, after, _ = key
    return old, 0, route, after, 0


def observe(client, prefixes, model=None):
    if model is not None and model.keys() != GRID:
        raise SystemExit("Missing successor inputs")
    cases = None if model is None else set(model)
    logs = []
    for before, after in replay(client, "restart::recovery_quorum::confirm", cases, ignored=True):
        rows = typed(after, Row)
        key = rows[0][:4]
        if typed(before, fresh.Row) != prefixes.get(parent(key)):
            raise SystemExit(f"Different parent votes or stores for {key}")
        logs.append(rows)
    return index(logs)


def check_join(logs, prefixes):
    for key, rows in logs.items():
        last = prefixes[parent(key)][-1]
        signed = 2 if last.commits_y & 1 else 3
        seen = 2 if last.saved_a & 1 else 3 if last.nil_seen else 1
        round_two = int(last.route in (7, 8))
        if (last.entered_two, last.prevoted_two, last.prevote_two_x) != (
                round_two, round_two, int(last.route == 8)):
            raise SystemExit(f"Wrong signing round before successor at {key}")
        if round_two:
            # A's later prevote cannot change the deciding round or the
            # precommit that the next proposer receives.
            before = logs[(key[0], 4, *key[2:])]
            if any(a._replace(route=4) != b for a, b in zip(rows, before)):
                raise SystemExit(f"Newer prevote changed the prior commit at {key}")
        if (last.applied, last.disk6, last.halted) != (7, 7, 0) or any(
                (r.signed, r.seen_a, r.seen_b, r.seen_c) != (signed, seen, 1, 1) for r in rows):
            raise SystemExit(f"Decision does not preserve the local observations at {key}")
        if key[-1] == 2:
            never = logs[(*key[:3], 0)]
            if any(a._replace(arrival=0, delivered=0) != b for a, b in zip(rows, never)):
                raise SystemExit(f"Late receipt changed a frozen LastCommit at {key}")


def controls(logs):
    for rows in logs.values():
        yield rows[:-1]
        for step, fields in (
            (1, "signed seen_a seen_b seen_c anchor"), (2, "delivered memory"),
            (3, "prepare"), (4, "memory delivered"), (5, "embedded processed process"),
            (6, "processed prevotes miss"), (7, "precommits"), (8, "applied decided confirmed seen7"),
            (9, "reopened seen_a confirmed miss"),
        ):
            for name in fields.split():
                yield changed(rows, step - 1, **{name: getattr(rows[step - 1], name) ^ 1})
        # Exchanging nil and absent preserves the miss. Require the
        # correct signature flag at every subsequent boundary anyway.
        if rows[-1].confirmed in (1, 3):
            other = 4 - rows[-1].confirmed
            fields = ("prepare", "embedded", "process", "decided", "confirmed")
            yield tuple(r._replace(**{f: other for f in fields if getattr(r, f)}) for r in rows)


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
    prefixes = fresh.index(tlc(jar, fresh.SCENARIO, module=fresh.MODULE, row_type=fresh.Row))
    check_join(model, prefixes)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        stock = stock_consensus(client / "tools/etna-comet", "--build-wire",
                                str(client / "crates/abci/etna-wire.test"))
        print(f"Etna ABCI at {revision} with {stock['module']}", flush=True)
        native = observe(client, prefixes)
        check_join(native, prefixes)
        driven = observe(client, prefixes, model)
        check_join(driven, prefixes)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="three ABCI apps + CometBFT", control_batch=120,
            control_key=lambda rows: rows[0][:4])


if __name__ == "__main__":
    main()
