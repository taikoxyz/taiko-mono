"""Replay signed blocks with the committee and live seats from the same Forge run."""

import json
import os
from collections import namedtuple

import successor
from bond import forge_rows
from check import changed, protocol, run, tlc
from client import replay
from restart import compare, typed
from wait import index as by_input

TESTS = {f"test_roster{n}()": n for n in range(1, 7)}
SCHEDULES = {(profile, *key) for profile in range(1, 4) for key in successor.INPUTS}
Raw = namedtuple("Raw", ("mode height bitmap full word_a word_b word_c eff count_a count_b "
                         "count_c paid exit_height snap total").split()
                 + [f"w{i}" for i in range(256)] + ["from133"])
Vote = namedtuple("Vote", ("profile", *successor.Row._fields, "b_power", "child_b", "child_a"))
ACCOUNTING = (*Raw._fields[3:14], "units")
Row = namedtuple("Row", (*Vote._fields, *ACCOUNTING))


def index_stores(traces):
    # Only 134 has two different parents at the same height and bitmap.
    expected = {(mode, h, 0, 0) for mode in TESTS.values() for h in range(127, 132)}
    expected.update((mode, 131, (mode + 1) // 2, 0) for mode in range(1, 5))
    expected.update({(2, 132, 1, 0), (4, 132, 0, 0), (6, 132, 0, 0)})
    expected.update((mode, h, 0, 0) for mode in (4, 6) for h in (133, 134))
    expected.update((2, 133, bit, 0) for bit in (0, 1))
    expected.update((2, 134, bit, parent) for bit in (0, 1) for parent in (0, 1))
    stores = {}
    for rows in traces:
        if not rows or len({r.mode for r in rows}) != 1:
            raise SystemExit("Empty or mixed committee history")
        for row in rows:
            key = (*row[:3], row.from133)
            if key in stores or row.snap != row.height or row.total % 10**9:
                raise SystemExit(f"Duplicate or malformed committee storage {key}")
            stores[key] = row
    if stores.keys() != expected:
        raise SystemExit(f"Missing or extra committee storage {stores.keys() ^ expected}")
    return stores


def storage(row):
    # Only the storage interface crosses into Rust. Keep the balances and
    # miss counters on the contract side of the comparison.
    return (*row[:3], row[4:7], "".join(f"{x:064x}" for x in row[13:-1]))


def client_posts(stores):
    # Rust reads only the three key slots and 258 snapshot words. Share
    # those inputs only after comparing them across both 133 histories.
    posts = {}
    for row in stores.values():
        key, post = row[:3], storage(row)
        if posts.setdefault(key, post) != post:
            raise SystemExit(f"Conflicting client storage for {key}")
    return [posts[key] for key in sorted(posts)]


def forge(revision):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    with protocol(revision, "RosterWireTrace.t.sol") as work:
        output = run(["forge", "test", "--offline", "-vv", "--json",
                      "--match-contract", "^RosterWireTraceTest$"], work, env=env, timeout=300)
    suite = json.loads(output)["alignment/RosterWireTrace.t.sol:RosterWireTraceTest"]
    return index_stores(forge_rows(suite["test_results"], TESTS, "ROSTER", Raw))


def with_accounting(row_type, vote, state):
    return row_type(*vote, *state[3:14], state.total // 10**9)


def delayed_rows(stores, votes, row_type, start, heights, *, initial_bitmap=0):
    # A new header can be visible before Commit. Keep the committed
    # branch until its stored height changes, including across proposals.
    height, bitmap, from133 = start, initial_bitmap, 0
    history = []
    for vote in votes:
        applied, child = heights(vote)
        if applied != height:
            if applied != height + 1 or (height >= 130 and child != height + 1):
                raise SystemExit(f"No consecutive header for {vote}")
            # Forge continues just one of the sibling post-states at
            # 131 in each profile. Never graft 132 onto the other one.
            if height == 131 and bitmap != {1: 1, 2: 2, 3: 0}[vote.profile]:
                raise SystemExit(f"No continuation of bitmap {bitmap} at 131")
            if height == 133:
                from133 = bitmap
            height = applied
            bitmap = vote.miss if height > 130 else 0
        key = vote.profile * 2, height, bitmap, from133
        if key not in stores:
            raise SystemExit(f"No contract post-state for {vote}")
        state = stores[key]
        history.append(with_accounting(row_type, vote, state))
    return tuple(history)


def join(stores, vote):
    # A still has the parent at event 7. Only A's own Commit exposes
    # its new state, using the actual bitmap even when B signed alone.
    mode = 2 * (vote.profile - 1) + vote.power - 1
    key = mode, vote.a_applied, vote.miss if vote.a_applied == 131 else 0, 0
    if key not in stores or vote.a_applied not in (130, 131):
        raise SystemExit(f"No contract post-state for {vote}")
    return with_accounting(Row, vote, stores[key])


def index(traces):
    return by_input(traces, SCHEDULES, inputs=lambda row: row[:4])


def controls(logs):
    bad = []
    for trace in logs.values():
        first, last = trace[0], trace[-1]
        signed = next(i for i, row in enumerate(trace) if row.event == 5)
        bad.extend([
            trace[:signed] + trace[signed + 1:],
            changed(trace, signed, prevotes=trace[signed].prevotes ^ 1),
            changed(trace, 0, b_power=5 - first.b_power),
            changed(trace, -2, child_b=3 - last.child_b),
            changed(trace, -2, a_applied=131),
            changed(trace, -1, child_a=1),
            changed(trace, -1, embedded=1 if last.embedded == 2 else 2),
            changed(trace, -1, miss=0 if last.miss else 1),
            changed(trace, -1, full=131),
            changed(trace, -1, snap=130),
            changed(trace, -1, units=last.units - 1),
            changed(trace, -1, count_a=1 - last.count_a),
            changed(trace, -1, count_b=1),
            changed(trace, -1, count_c=1),
        ])
        if last.profile == 3:
            bad.append(changed(trace, -1, word_c=0, word_a=1, exit_height=0))
        if last.paid:
            bad.append(changed(trace, -1, paid=0, eff=first.eff, word_a=first.word_a))
        if last.b_power == 3:
            # Swap the two signatures with their masks, as if both were required.
            a = trace[signed + 1]._replace(precommits=0)
            b = trace[signed]._replace(prevotes=3)
            bad.append(trace[:signed] + (a, b) + trace[signed + 2:])
    return bad


def stage_stores(revision, client):
    stores = forge(revision)
    path = client / "crates/abci/rosters.json"
    path.write_text(json.dumps(client_posts(stores)))
    return stores


def verify(jar, revision, client, traces):
    module = "RosterWireTrace"
    model = index(tlc(jar, "RosterWait", module=module, row_type=Row))
    stores = stage_stores(revision, client)

    def observe(inputs):
        rows = replay(client, "roster_wire::replay", inputs, ignored=True)
        return index(tuple(join(stores, v) for v in typed(history, Vote)) for history in rows)

    native = observe(None)
    driven = observe(model.keys())
    compare(jar, "RosterWait", module, Row, model, driven, native, controls, traces,
            peer="contract committee")
    return stores
