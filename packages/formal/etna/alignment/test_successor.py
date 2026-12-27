"""Check which parts of the successor history must remain observable."""

import unittest

from successor import INPUTS, Row, controls, index


class TestSuccessor(unittest.TestCase):
    def setUp(self):
        # Both nodes have Y. A's vote reaches B between B's Commit for
        # 42 and its proposal for 43. B's saved seen commit stays put.
        self.early = (
            Row(3, 4, 1, 1, 2, 1, 1, 0, 2, 0, 0, 42, 42),
            Row(3, 4, 1, 2, 2, 1, 2, 0, 2, 0, 0, 42, 42),
            Row(3, 4, 1, 3, 2, 1, 2, 2, 0, 2, 0, 42, 42),
            Row(3, 4, 1, 4, 2, 1, 2, 2, 0, 3, 0, 42, 42),
            Row(3, 4, 1, 5, 2, 1, 2, 2, 0, 3, 2, 42, 42),
            Row(3, 4, 1, 6, 2, 1, 2, 2, 0, 3, 3, 42, 42),
            Row(3, 4, 1, 7, 2, 1, 0, 2, 0, 3, 3, 43, 42),
            Row(3, 4, 1, 8, 2, 1, 0, 2, 0, 3, 3, 43, 43),
        )

    def test_delivery_time_is_an_input(self):
        self.assertEqual(INPUTS, {(2, 2, 0)} | {
            (3, route, delivery) for route in range(2, 5) for delivery in range(3)
        })
        early = self.early
        for logs in [[], [()], [early, early], [early[:-1] + (early[-1]._replace(delivery=2),)]]:
            with self.subTest(logs=logs), self.assertRaises(SystemExit):
                index(logs, {(3, 4, 1)})

    def test_a_late_vote_changes_only_the_live_commit(self):
        tr = self.early
        bad = controls(index([tr], {(3, 4, 1)}))
        self.assertEqual(len(bad), len(set(bad)))
        self.assertNotIn(tr, bad)
        for i, fields in [(0, {"saved_a": 1}), (1, {"saved_b": 2}), (1, {"local_b": 1}),
                          (2, {"embedded": 1}), (2, {"miss": 1}), (3, {"prevotes": 2}),
                          (5, {"precommits": 2}), (6, {"b_applied": 42}), (6, {"a_applied": 43})]:
            self.assertIn((*tr[:i], tr[i]._replace(**fields), *tr[i + 1:]), bad)
        self.assertIn(tr[:1] + tr[2:], bad)
        self.assertIn(tuple(row._replace(delivery=2) for row in tr), bad)
        # Even a consistent bitmap for a whole different LastCommit is wrong.
        self.assertIn(tuple(row._replace(embedded=1, miss=1) if row.embedded else row
                            for row in tr), bad)

    def test_nil_and_absent_stay_distinct_even_with_the_same_miss(self):
        nil = tuple(row._replace(route=3, saved_a=1, local_b=3 if row.local_b == 2 else row.local_b,
                                 embedded=3 if row.embedded else 0, miss=1 if row.embedded else 2)
                    for row in self.early)
        bad = controls(index([nil], {(3, 3, 1)}))
        self.assertIn(tuple(row._replace(embedded=1) if row.embedded else row for row in nil), bad)
        self.assertIn(tuple(row._replace(local_b=1) if row.local_b == 3 else row for row in nil), bad)
