"""Check the handoff across an incomplete commit, including lost replies."""

import unittest
from itertools import product
from unittest.mock import patch

import recovery_rollover as rollover
import recovery_store as store
from check import changed
from test_recovery_rollover import prefix, sample


def trace(mode, target, stop, sibling, advance):
    voters = (7, 6, 5, 6, 6)[mode]
    code = (21, 36, 33, 36, 36)[mode]
    leader = (1, 4, 4, 2, 4)[mode]
    child = (2, 2, 4, 4, 4)[mode]
    signed = 131 if voters & target else (128 if mode in (1, 2) else 129)
    # Values after the cut, before process-local fields are cleared.
    comet = 131 if stop == 6 else 130
    latest = 130 if stop < 2 else 131
    el = 130 if stop == 0 else 131
    disk = 130 if stop < 3 else 131
    live = 130 if stop < 4 else 131
    pending = 131 if 1 <= stop <= 3 else 0
    key = mode, target, stop, sibling, advance
    trust = 126 if sibling else 127
    view = sibling, 126 if sibling == 1 else 127, int(not sibling)
    # Expect each field independently, including the actual forkchoice
    # writes. A known target need not have its record yet.
    boot = (0, 128, 2) if advance in (2, 3) else view
    known = 128 if advance in (2, 3) else trust
    ready = 0 if advance == 3 else known
    decided = (0, 128 if advance else 127, 2 if advance else 1,
               2 if sibling and advance in (0, 1) else 0, 0)
    masks = code, code, signed, voters, voters
    saved = disk, 126 if disk == 130 else 127, 126 if stop <= 3 else 127
    replay = int(disk == 130)
    return (
        store.Row(*key, 0, 131, comet, latest, live, 0, int(stop > 0), int(stop > 3),
                  int(stop > 4), *masks, leader, voters, voters,
                  saved[0], live, pending, el, *saved[1:], trust, code, *view, 0, int(not sibling),
                  trust, 131 if stop else 0, 127 if stop else 0),
        store.Row(*key, 1, 131, comet, latest, disk, 0, 0, 0, 0, *masks, 0, 0, 0,
                  saved[0], disk, 0, el, *saved[1:], ready, code, *boot, 0, 0, known, 0, 0),
        store.Row(*key, 2, 131, 131, 131, 131, int(comet == 130), replay, replay, replay,
                  *masks, 0, 0, 0, 131, 131, 0, 131, 127, 126 if stop == 3 else 127,
                  ready, code, *decided, known, 131 if replay and ready else 0, 127 if replay else 0),
        store.Row(*key, 3, 132, 132, 132, 132, 0, 1, 1, 1, code, code,
                  132 if voters & target else signed, voters, voters, child, voters, voters,
                  132, 132, 0, 132, 128, 128, 128, code, 0, 128, 2, 0, 1, 128, 132, 128),
    )


class StoreReplay(unittest.TestCase):
    def setUp(self):
        self.logs = {k: trace(*k) for k in product(range(5), (1, 2, 4), range(7), (0,), (0,))}
        for mode, bit in ((1, 1), (2, 2), (3, 1), (4, 1)):
            for sibling, advance in product((1, 2), range(4)):
                key = mode, bit, 0, sibling, advance
                self.logs[key] = trace(*key)
        self.old = prefix((0, 1))
        self.parents = {}
        for m in range(5):
            base = sample((0, 1, m, 0))[:-1]
            code = (21, 36, 33, 36, 36)[m]
            voters = (7, 6, 5, 6, 6)[m]
            self.parents[m] = tuple(r._replace(
                saved=code, future=code, after=code,
                seen=7 if r.height <= 128 or (r.height == 129 and m == 3)
                else 5 if r.height == 129 and m == 4 else voters) for r in base)

    def test_exact_grid_and_phase_order(self):
        rows = self.logs.pop((4, 1, 3, 0, 0))
        for bad in ([], [rows[:3]], [rows[1:]], [rows[::-1]], [rows, rows], [rows+rows],
                    [changed(rows, 1, stop=5)], [rows[:2] + (rows[2]._replace(step=1), rows[3])]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                store.index([*self.logs.values(), *bad])
        self.logs[4, 1, 3, 0, 0] = rows
        self.assertEqual(store.GRID, self.logs.keys())
        self.assertEqual(store.index(self.logs.values()), self.logs)

    def test_both_paths_compare_both_prefixes(self):
        results = [(self.old, self.parents[m], rows) for (m, *_), rows in self.logs.items()]
        with patch.object(store, "replay", return_value=results) as run:
            for model in (None, self.logs):
                self.assertEqual(store.observe("client", self.old, self.parents, model), self.logs)
            self.assertEqual([c.args[2] for c in run.call_args_list], [None, store.GRID])
            a, b, c = results[0]
            for x, y in ((a[1:], b), (a, b[:3]), (a, changed(b, 1, old_b=37)),
                         (changed(a, -1, ready=1), b), (a, changed(b, 3, seen=6))):
                run.return_value = [(x, y, c), *results[1:]]
                with self.assertRaisesRegex(SystemExit, "prefix"):
                    store.observe("client", self.old, self.parents)

    def test_lost_response_or_reply_and_prune_are_not_interchangeable(self):
        store.check_join(self.logs, self.parents)
        for stop, step, edits in (
                (0, 0, dict(replay=1)), (0, 0, dict(finals=1)), (1, 0, dict(response=131)), (1, 0, dict(pending=0)),
                (1, 1, dict(finals=1)), (1, 1, dict(proposer=4)), (1, 2, dict(pc=6)),
                (2, 1, dict(local=131)), (2, 1, dict(el=130)), (2, 2, dict(finals=0, commits=0)),
                (3, 0, dict(ack=1)), (3, 0, dict(disk=130)), (3, 1, dict(trust=126)),
                (3, 2, dict(floor=127)), (3, 3, dict(floor=126)), (4, 0, dict(ack=1)),
                (4, 2, dict(finals=1, commits=1)), (5, 0, dict(comet=131)), (6, 2, dict(replay=1)),
                (6, 3, dict(confirmed=5)), (6, 3, dict(last_vote=132))):
            key = (4, 1, stop, 0, 0)
            with self.subTest(stop=stop, step=step, edits=edits), self.assertRaises(SystemExit):
                store.check_join({key: changed(self.logs[key], step, **edits)}, self.parents)

    def test_replacing_a_sibling_does_not_release_the_replay(self):
        for sibling in (1, 2):
            key = 4, 1, 0, sibling, 0
            rows = self.logs.pop(key)
            for edits in ([], [changed(rows, 1, sibling=0)], [rows[:2] + self.logs[4, 1, 0, 0, 0][2:]]):
                with self.assertRaises(SystemExit):
                    store.index([*self.logs.values(), *edits])
            self.logs[key] = rows
            store.check_join({key: rows}, self.parents)
            for i, changes in ((0, dict(accepted=1)), (0, dict(tip=0)), (1, dict(finalized=1)),
                               (1, dict(trust=127)), (1, dict(latest=126 if sibling == 2 else 127)),
                               (2, dict(polls=1)), (2, dict(tip=sibling)), (2, dict(trust=127)),
                               (2, dict(finalized=0)), (3, dict(polls=2)), (3, dict(accepted=0))):
                with self.subTest(key=key, i=i, changes=changes), self.assertRaises(SystemExit):
                    store.check_join({key: changed(rows, i, **changes)}, self.parents)

    def test_worker_and_anchor_can_name_different_checkpoints(self):
        # Keep the same decided H131 and the same successor. Change only
        # the order of L1 finality, the worker read and the handshake.
        for sibling in (1, 2):
            cases = [self.logs[4, 1, 0, sibling, advance] for advance in range(4)]
            self.assertEqual(len({rows[3][5:] for rows in cases}), 1)
            self.assertEqual(len({rows[0][5:] for rows in cases}), 1)
            for advance, expected in enumerate(((127, 126, 126, 131, 2), (128, 126, 126, 131, 2),
                                                (128, 128, 128, 131, 0), (128, 128, 0, 0, 0))):
                key = 4, 1, 0, sibling, advance
                rows = cases[advance]
                store.check_join({key: rows}, self.parents)
                row = rows[2]
                self.assertEqual((row.latest, row.known, row.trust, row.safe, row.polls), expected)
                self.assertEqual((row.floor, row.checkpoint, row.settled), (127, 127, 127))
                for step, field in product(range(4), ("trust", "known", "safe", "settled")):
                    value = getattr(rows[step], field)
                    with self.subTest(key=key, step=step, field=field), self.assertRaises(SystemExit):
                        store.check_join({key: changed(rows, step, **{field: 0 if value else 128})},
                                         self.parents)

    def test_overtaking_does_not_replace_the_decided_anchor(self):
        for advance, step, edits in (
                (1, 1, dict(finalized=2)), (1, 2, dict(latest=127)), (1, 2, dict(trust=128, known=128)),
                (2, 1, dict(tip=2)), (2, 2, dict(polls=2)), (2, 2, dict(checkpoint=128, floor=128, settled=128)),
                (2, 2, dict(settled=128)), (3, 1, dict(trust=128)), (3, 2, dict(known=0)),
                (3, 2, dict(safe=131)), (3, 2, dict(settled=0)), (3, 3, dict(trust=0, safe=0))):
            key = 4, 1, 0, 2, advance
            with self.subTest(key=key, step=step, edits=edits), self.assertRaises(SystemExit):
                store.check_join({key: changed(self.logs[key], step, **edits)}, self.parents)
        rows = self.logs.pop((4, 1, 0, 2, 2))
        with self.assertRaises(SystemExit):
            store.index([*self.logs.values(), changed(rows, 2, advance=3)])

    def test_alter_each_boundary_including_only_the_durable_copy(self):
        for k in ((4, 1, 3, 0, 0), (0, 1, 0, 0, 0), (2, 2, 5, 0, 0),
                  (2, 2, 0, 2, 0), (2, 2, 0, 2, 3)):
            rows = self.logs[k]
            controls = list(store.controls({k: rows}))
            self.assertEqual(len(controls), len(set(controls)))
            self.assertNotIn(rows, controls)
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], controls)
                for col in range(5, len(row)):
                    variant = list(row)
                    variant[col] ^= 1
                    altered = list(rows)
                    altered[i] = store.Row(*variant)
                    self.assertIn(tuple(altered), controls)

    def test_extra_forge_height_is_required_only_for_the_successor(self):
        cases = {f"test_rollover{m}()": {
            "status": "Success",
            "decoded_logs": [
                f"{gen} {m} {h} 1 {min(h, 128)} 0x{'00'*32} 0x{'00'*(258*32)}"
                for gen in ("G0", "G1") for h in (range(124, 130) if gen == "G0" else range(127, 133))]
        } for m in range(5)}
        old, new = rollover.snapshots(cases, successor=True)
        self.assertEqual([len(x) for x in old+new], [6]*10)
        self.assertEqual(new[-1][-1][:4], (4, 132, 1, 128))
        with self.assertRaises(SystemExit):
            rollover.snapshots(cases)
        cases["test_rollover0()"]["decoded_logs"].pop()
        with self.assertRaises(SystemExit):
            rollover.snapshots(cases, successor=True)
