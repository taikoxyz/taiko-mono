"""Validate the full G0/G1 join, asymmetric decisions and retry evidence."""

import unittest
from itertools import product
from unittest.mock import patch

import recovery_finality as finality
from check import changed
from test_recovery_rollover import prefix, sample


def make(mode, early, poll):
    keys = (7, 6, 5, 6, 6)[mode]
    code = (21, 36, 33, 36, 36)[mode]
    leaders = ((1, 2), (4, 2), (4, 4), (2, 4), (4, 4))[mode]
    rounds = []
    for n, actor in enumerate(leaders):
        view = early if n == 0 else early | keys
        ready = view if poll else 0
        full = int(bool(actor & view))
        accepted = view if full else 0
        prevotes = accepted & keys
        ok = prevotes == keys
        late = 7 - view if ok else 0
        all_peers = 7 if ok else 0
        rounds.append(finality.Row(
            mode, early, poll, n, code, actor, full, prevotes, keys - prevotes,
            keys if ok else 0, 0 if ok else keys, all_peers, all_peers, keys if ok else 0,
            keys if ok else 0, code, code, view, ready, actor, accepted, 7 - view if full else 0,
            0 if full else 7, view if ok else 0, late, late, view if late else 0,
            all_peers, 7 if ok else ready, 126 + ok, 126 + ok, code))
        if ok:
            break
    return tuple(rounds)


class Finality(unittest.TestCase):
    def setUp(self):
        self.logs = {k: make(*k) for k in product(range(5), range(8), range(2))}
        self.parents = {m: tuple(r._replace(saved=code, future=code, seen=seen, after=code)
                                 for r in sample((0, 1, m, 0))[:-1])
                        for m, code, seen in zip(range(5), (21, 36, 33, 36, 36), (7, 6, 5, 6, 6))}
        self.old = prefix((0, 1))

    def test_grid_requires_the_original_round_order_and_every_input(self):
        self.assertEqual(finality.GRID, self.logs.keys())
        self.assertEqual(finality.index(self.logs.values()), self.logs)
        key = (1, 4, 1)
        both = self.logs.pop(key)
        for broken in ([], [both, both], [both[::-1]], [both[1:]], [both[:-1]], [both + both],
                       [changed(both, 0, poll=0)], [changed(both, 0, round=1)]):
            with self.subTest(broken=broken), self.assertRaises(SystemExit):
                finality.index([*self.logs.values(), *broken])

    def test_compare_both_prefixes_on_both_replay_paths(self):
        triples = [(self.old, self.parents[m], r) for (m, _, _), r in self.logs.items()]
        with patch.object(finality, "replay", return_value=triples) as run:
            for model in (None, self.logs):
                self.assertEqual(finality.observe("client", self.old, self.parents, model), self.logs)
            self.assertEqual([c.args[2] for c in run.call_args_list], [None, finality.GRID])
            a, b, c = triples[0]
            for x, y in ((a[:-1], b), (changed(a, -1, ready=1), b), (a, b[1:]),
                         (a, changed(b, 0, old_b=37)), (a, changed(b, 2, future=33)),
                         (a, self.parents[3]), (a, changed(b, -1, floor=127))):
                run.return_value = [(x, y, c), *triples[1:]]
                with self.assertRaisesRegex(SystemExit, "prefix"):
                    finality.observe("client", self.old, self.parents)

    def test_join_needs_the_right_voters_and_latest_seen_commit(self):
        finality.check_join(self.logs, self.parents)
        for field in ("saved", "after", "future", "seen", "checkpoint", "floor"):
            parents = dict(self.parents)
            parents[2] = changed(parents[2], -1, **{field: 0})
            with self.subTest(field=field), self.assertRaises(SystemExit):
                finality.check_join(self.logs, parents)

    def test_lagging_voter_and_lagging_observer_are_distinct(self):
        for key, edits in {
                (1, 4, 1): ((0, dict(locked=7, precommits=4)), (0, dict(nil_pv=0)),
                            (0, dict(committed=7)), (0, dict(checkpoint=127, floor=127)),
                            (0, dict(view=6)), (1, dict(confirmed=5)), (1, dict(trusted=6))),
                (2, 5, 0): ((0, dict(waited=0)), (0, dict(cold=0, hot=7)), (0, dict(ahead=7)),
                            (0, dict(matched=5)), (0, dict(accepted=7)), (0, dict(applied=5))),
                (0, 6, 0): ((0, dict(full=1)), (0, dict(empty=0, lag=7)), (0, dict(prevotes=6))),
        }.items():
            rows = self.logs[key]
            for slot, fields in edits:
                with self.subTest(key=key, fields=fields), self.assertRaises(SystemExit):
                    finality.check_join({key: changed(rows, slot, **fields)}, self.parents)
            if len(rows) == 2:
                with self.assertRaises(SystemExit):
                    finality.check_join({key: rows[:-1]}, self.parents)

    def test_a_renumbered_retry_cannot_replace_the_initial_view(self):
        for key, rows in self.logs.items():
            if len(rows) == 2:
                bad = (rows[1]._replace(round=0),)
                with self.subTest(key=key), self.assertRaises(SystemExit):
                    finality.index({**self.logs, key: bad}.values())

    def test_every_observation_and_a_dropped_retry_are_challenged(self):
        bad = list(finality.controls(self.logs))
        self.assertEqual(len(bad), len(set(bad)))
        controls = set(bad)
        self.assertTrue(controls.isdisjoint(self.logs.values()))
        for rows in self.logs.values():
            if len(rows) == 2:
                self.assertIn(rows[:-1], controls)
                self.assertIn((rows[1]._replace(round=0),), controls)
            for n, row in enumerate(rows):
                for field in row._fields[3:]:
                    self.assertIn(changed(rows, n, **{field: getattr(row, field) ^ 1}), controls)
