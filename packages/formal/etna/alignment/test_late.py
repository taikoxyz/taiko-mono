"""Exercise the two-validator schedule keys and the late delivery controls."""

import unittest

from late import INPUTS, Row, controls, index


class TestLate(unittest.TestCase):
    def setUp(self):
        # B decides Y before A finishes processing X. B's commit arrives
        # before the block, so A's round changes without another proposal.
        self.cold = (
            Row(3, 3, 1, 0, 0, 41, 0, 0, 41, 0),
            Row(3, 3, 2, 0, 1, 41, 0, 0, 41, 0),
            Row(3, 3, 3, 0, 1, 42, 0, 0, 41, 0),
            Row(3, 3, 4, 1, 1, 42, 0, 0, 41, 0),
            Row(3, 3, 6, 1, 1, 42, 1, 0, 41, 0),
            Row(3, 3, 7, 1, 1, 42, 1, 0, 42, 2),
        )
        self.warm = (
            Row(2, 2, 1, 0, 0, 41, 0, 0, 41, 0),
            Row(2, 2, 4, 1, 0, 41, 0, 0, 41, 0),
            Row(2, 2, 2, 1, 1, 41, 0, 0, 41, 0),
            Row(2, 2, 5, 1, 1, 41, 1, 1, 41, 0),
            Row(2, 2, 3, 1, 1, 42, 1, 1, 41, 0),
            Row(2, 2, 7, 1, 1, 42, 1, 1, 42, 2),
        )

    def test_keys_separate_power_from_delivery(self):
        self.assertEqual(INPUTS, {(2, 2), (3, 2), (3, 3), (3, 4)})
        for logs in ([], [()], [self.cold, self.cold], [self.cold, self.warm],
                     [self.cold[:-1] + self.warm[-1:]], [self.cold[1:] + self.warm[:1]]):
            with self.subTest(logs=logs), self.assertRaises(SystemExit):
                index(logs, {(3, 3)})

    def test_both_stores_and_the_vote_before_catch_up_are_observable(self):
        logs = index([self.cold, self.warm], {(2, 2), (3, 3)})
        bad = controls(logs)
        self.assertEqual(len(set(bad)), len(bad))
        self.assertTrue(set(bad).isdisjoint(logs.values()))
        for i, fields in [(1, {"peer_y": 0}), (2, {"peer_applied": 41}), (3, {"first": 0}),
                          (3, {"round": 1}), (4, {"applied": 42}), (4, {"checked_y": 1}),
                          (5, {"selected": 1})]:
            tr = self.cold
            self.assertIn((*tr[:i], tr[i]._replace(**fields), *tr[i + 1:]), bad)
        self.assertIn(self.cold[:4] + self.cold[5:], bad)
        self.assertIn(tuple(row._replace(power=2) for row in self.cold), bad)
        self.assertIn(tuple(row._replace(checked_y=0) for row in self.warm), bad)

    def test_peer_application_is_distinct_from_local_knowledge(self):
        delayed = tuple(row._replace(route=4) for row in self.cold[:4]) + (
            Row(3, 4, 5, 1, 1, 42, 1, 1, 41, 0),
            Row(3, 4, 7, 1, 1, 42, 1, 1, 42, 2),
        )
        logs = index([self.cold, delayed], {(3, 3), (3, 4)})
        bad = controls(logs)
        self.assertIn(tuple(row._replace(route=3) for row in delayed), bad)
        self.assertIn(tuple(row._replace(route=4) for row in self.cold), bad)
        self.assertNotIn(delayed, bad)
        self.assertNotIn(self.cold, bad)
