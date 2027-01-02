"""Keep locally seen, delivered and confirmed votes apart."""

import unittest
from unittest.mock import patch

import recovery_confirm as confirm
import recovery_fresh as fresh
from check import changed


def sample(key):
    fields = [0] * (len(confirm.Row._fields) - 5)
    return tuple(confirm.Row(*key, step, *fields) for step in range(1, 10))


def prefix(key):
    old, route, after, _ = key
    return tuple(fresh.Row(old, 0, route, after, 0, step, *([0] * (len(fresh.Row._fields) - 6)))
                 for step in range(1, 15))


class Confirmation(unittest.TestCase):
    def setUp(self):
        self.logs = {key: sample(key) for key in confirm.GRID}
        self.pre = {prefix(key)[0][:5]: prefix(key) for key in confirm.GRID}

    def test_both_pins_and_three_receipt_windows(self):
        expected = {(o, r, h, t) for o in (0, 1) for r in (0, 4, 5, 7, 8)
                    for h in (2, 10) for t in (0, 1, 2)}
        self.assertEqual(confirm.GRID, expected)
        self.assertEqual(len(self.logs), 60)
        self.assertEqual(len(self.pre), 20)
        rows = self.logs[1, 5, 2, 2]
        for end in (rows[:-1], rows[::-1], changed(rows, 0, route=4)):
            with self.assertRaises(SystemExit):
                confirm.index(end if x is rows else x for x in self.logs.values())

    def test_both_directions_compare_the_entire_prefix(self):
        pairs = [(prefix(k), rows) for k, rows in self.logs.items()]
        with patch.object(confirm, "replay", return_value=pairs) as run:
            self.assertEqual(confirm.observe("client", self.pre), self.logs)
            self.assertEqual(confirm.observe("client", self.pre, self.logs), self.logs)
            self.assertEqual([c.args[2] for c in run.call_args_list], [None, confirm.GRID])
            for first in (pairs[0][0][:-1], changed(pairs[0][0], 7, valid_x=1)):
                run.return_value = [(first, pairs[0][1]), *pairs[1:]]
                with self.assertRaises(SystemExit):
                    confirm.observe("client", self.pre)

    def test_next_round_prevote_does_not_replace_the_earlier_precommit(self):
        self.pre = {k: changed(rows, -1, applied=7, disk6=7, commits_y=7 if k[2] == 0 else 6,
                              saved_a=7 if k[2] == 0 else 6, nil_seen=int(k[2] in (4, 7, 8)),
                              entered_two=int(k[2] >= 7), prevoted_two=int(k[2] >= 7),
                              prevote_two_x=int(k[2] == 8))
                    for k, rows in self.pre.items()}
        logs = {key: tuple(r._replace(signed=2 if key[1] == 0 else 3, seen_b=1, seen_c=1,
                                      seen_a={0: 2, 4: 3, 5: 1, 7: 3, 8: 3}[key[1]]) for r in rows)
                for key, rows in self.logs.items()}
        confirm.check_join(logs, self.pre)
        k = (0, 0, 8, 2, 0)
        for field in ("entered_two", "prevoted_two", "prevote_two_x", "nil_seen"):
            with self.assertRaises(SystemExit):
                confirm.check_join(logs, {**self.pre, k: changed(self.pre[k], -1, **{field: 0})})
        k = (1, 8, 10, 1)
        with self.assertRaises(SystemExit):
            confirm.check_join({**logs, k: changed(logs[k], 4, embedded=2)}, self.pre)

    def test_vote_receipt_and_miss_have_independent_controls(self):
        rows = self.logs[0, 5, 10, 1]
        bad = list(confirm.controls({rows[0][:4]: rows}))
        self.assertEqual(len(set(bad)), len(bad))
        for step, name in ((1, "signed"), (2, "memory"), (3, "prepare"), (4, "delivered"),
                           (5, "embedded"), (6, "miss"), (7, "precommits"), (8, "decided"),
                           (9, "reopened")):
            self.assertIn(changed(rows, step - 1, **{name: 1}), bad)
