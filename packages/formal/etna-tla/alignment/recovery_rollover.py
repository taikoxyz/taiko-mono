"""Follow G1 votes through two committee changes and the first wait for settlement."""

import argparse
import json
import os
from collections import namedtuple
from contextlib import contextmanager
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory

import recovery_fresh as fresh
import recovery_rounds as rounds
from check import REVISION, ROOT, changed, protocol, run, tlc
from client import replay, stage
from restart import compare, stock_consensus, typed
from snapshot import observations
from wait import index as index_inputs

MODULE = "RecoveryRolloverTrace"
SCENARIO = "RecoveryRollover"
Row = namedtuple("Row", "old branch mode cut heads129 old_a old_b old_c pv2 height proposer signers "
                        "prevotes precommits applied saved future seen confirmed restarted "
                        "exact_pv exact_pc reopened prepared processed committed app_next after source "
                        "stamp full units remainder included blocked matched checkpoint floor rechecked")
GRID = set(product(range(2), range(3), range(5), (0, 126, 127, 128, 129, 130, 131)))


def index(histories):
    logs = index_inputs(histories, GRID, inputs=lambda row: row[:4])
    for key, rows in logs.items():
        if tuple(r.height for r in rows) != (127, 128, 129, 130, 131):
            raise SystemExit(f"Incomplete G1 history for {key}")
    return logs


def prefixes(jar):
    def export(module):
        return module.index(tlc(jar, module.SCENARIO, module=module.MODULE, row_type=module.Row))

    locked, delayed = export(rounds), export(fresh)
    result = {}
    for old in (0, 1):
        # Include both startup observations through the own-L1 check.
        # Discard the old projections' supplied first decision and Commit.
        result[old, 0] = locked[old, 0, 0, 1, 0, 2][:-2]
        result[old, 1] = delayed[old, 1, 8, 10, 2][:-2]
        result[old, 2] = delayed[old, 1, 8, 10, 0][:-2]
    return result


def before_landing(jar):
    # Old branch 1 has B and C at 129 while A only prevoted in round two.
    # Take four heights before the unsigned probe in the original projection.
    old = prefixes(jar)
    histories = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    check_join(histories, old)
    return old[0, 1], {m: histories[0, 1, m, 0][:-1] for m in range(5)}


def joined(records, old, parents, kind):
    for before, prefix, actual in records:
        rows = typed(actual, kind)
        mode = rows[0].mode
        if typed(before, fresh.Row) != old or typed(prefix, Row) != parents.get(mode):
            raise SystemExit(f"Different G0 or G1 prefix for {rows[0][:3]}")
        yield rows


def snapshots(tests, *, successor=False):
    end = 132 if successor else 131
    modes = range(5)
    if set(tests) != {f"test_rollover{i}()" for i in modes}:
        raise SystemExit("Unexpected staking history grid")
    for test in tests.values():
        labels = [line.split()[0] for line in test["decoded_logs"] if line.startswith(("G0 ", "G1 "))]
        if labels != ["G0"] * 6 + ["G1"] * (end - 126):
            raise SystemExit("Unexpected generation order in the staking history")
    return (observations(tests, modes, range(124, 130), "rollover", label="G0"),
            observations(tests, modes, range(127, end + 1), "rollover", label="G1"))


def stake_inputs(work, client, *, successor=False):
    contract = "RecoveryStoreTest" if successor else "RolloverTraceTest"
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    output = run(["forge", "test", "--offline", "-vv", "--json", "--match-contract",
                  f"^{contract}$"], work, env=env, timeout=300)
    tests = json.loads(output)[f"alignment/RolloverTrace.t.sol:{contract}"]["test_results"]
    for gen, cases in enumerate(snapshots(tests, successor=successor)):
        (client / "crates/abci" / f"g{gen}-words.json").write_text(json.dumps(cases))


def observe(client, parents, model=None):
    if model is not None and model.keys() != GRID:
        raise SystemExit("Missing rollover inputs")
    cases = None if model is None else set(model)
    logs = []
    for before, after in replay(client, "restart::recovery_quorum::rollover", cases, ignored=True):
        rows = typed(after, Row)
        key = rows[0][:4]
        kind = rounds.Row if key[1] == 0 else fresh.Row
        if typed(before, kind) != parents.get(key[:2]):
            raise SystemExit(f"Different G0 or startup prefix for {key}")
        logs.append(rows)
    return index(logs)


def check_join(logs, parents):
    # The G0 ballots, pending updates and cold-start cut must not change
    # any G1 observation apart from the recorded reopen operations.
    reference = {}
    for key, rows in logs.items():
        old, branch, mode, cut = key
        last = parents[old, branch][-1]
        if ((last.generation, last.halted, last.disk, last.ready, last.el43, last.pending)
                != (1, 7, 42, 7, 0, 0) or last.applied != last.el45):
            raise SystemExit(f"Unconfirmed restart at {key}")
        # G0 has (1,1,2) after height 128, then (1,0,0) if 129 committed.
        future = tuple(1 if last.applied & bit else 37 for bit in (1, 2, 4))
        pv2 = last.prevote_two_x if branch else 0
        if (branch == 0 and last.lock0 != 1) or (branch and pv2 != 1):
            raise SystemExit(f"Missing G0 lock or later prevote at {key}")
        for i, r in enumerate(rows):
            if r[4:9] != (last.el45, *future, pv2):
                raise SystemExit(f"Stale handoff evidence at {key}, height {r.height}")
            reopened = 126 <= cut <= r.height
            record = 127 if cut == 131 else 126
            if (r.restarted, r.reopened, r.rechecked) != (
                    int(cut == r.height), 7 if reopened else 0, record if reopened else 0):
                raise SystemExit(f"Wrong restart boundary at {key}, height {r.height}")
            # Only the fifth height needs the new checkpoint. The first
            # prepare at that height is unsigned and cannot move the floor.
            landing = (7, r.proposer, 7, 127, 127) if r.height == 131 else (0, 0, 0, 126, 126)
            actual = (r.included, r.blocked, r.matched, r.checkpoint, r.floor)
            if r.proposer not in (1, 2, 4) or actual != landing:
                raise SystemExit(f"Wrong settlement boundary at {key}, height {r.height}")
            if (r.prepared, r.processed, r.committed, r.app_next, r.after) != (
                    r.proposer, 7, r.applied, r.saved, r.future):
                raise SystemExit(f"ABCI and Comet disagree at {key}, height {r.height}")
            if (r.confirmed, r.signers, r.saved) != (
                    rows[i - 1].seen if i else 0, rows[i - 1].saved if i else 21,
                    rows[i - 1].future if i else 21):
                raise SystemExit(f"Broken G1 successor at {key}, height {r.height}")
        same = tuple(r._replace(restarted=0, reopened=0, rechecked=0)[9:] for r in rows)
        if reference.setdefault(mode, same) != same:
            raise SystemExit(f"Different G1 votes or stores for mode {mode} at {key}")


def controls(logs):
    for rows in logs.values():
        yield rows[:-1]
        for slot, fields in (
            (0, "heads129 old_a old_b old_c pv2 proposer prepared exact_pv exact_pc prevotes precommits"),
            (1, "saved future restarted reopened app_next committed full units remainder"),
            (2, "signers exact_pv exact_pc processed seen applied after"),
            (3, "confirmed source signers prevotes precommits reopened stamp full checkpoint floor"),
            (4, "included blocked matched checkpoint floor signers confirmed prepared seen future "
                "restarted reopened rechecked"),
        ):
            for field in fields.split():
                yield changed(rows, slot, **{field: getattr(rows[slot], field) ^ 1})
        if rows[0].mode == 4:
            # Give both consecutive committees the other's votes. Their
            # total voting powers and cardinalities would still agree.
            yield rows[:2] + tuple(
                r._replace(signers=other.signers, prevotes=other.prevotes,
                           precommits=other.precommits, seen=other.seen)
                for r, other in zip(rows[2:4], rows[3:1:-1])) + rows[4:]
        if rows[0].heads129:
            # G0 validators that committed 129 had queued only A for 131.
            yield changed(rows, 4, signers=1, prevotes=1, precommits=1, seen=1,
                          proposer=1, prepared=1)


def options(description):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    return jar, revision, args.traces


@contextmanager
def runner(revision, *, successor=False):
    with TemporaryDirectory() as temp, protocol(revision, "RolloverTrace.t.sol") as work:
        client = stage(Path(temp), revision)
        stake_inputs(work, client, successor=successor)
        stock = stock_consensus(client / "tools/etna-comet", "--build-wire",
                                str(client / "crates/abci/etna-wire.test"))
        print(f"Etna ABCI at {revision} with {stock['module']}", flush=True)
        yield client


def main():
    jar, revision, traces = options(__doc__)
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    parents = prefixes(jar)
    check_join(model, parents)
    with runner(revision) as client:
        native = observe(client, parents)
        check_join(native, parents)
        driven = observe(client, parents, model)
        check_join(driven, parents)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="Forge + three ABCI apps + CometBFT", control_batch=210,
            control_key=lambda rows: rows[0][:4])


if __name__ == "__main__":
    main()
