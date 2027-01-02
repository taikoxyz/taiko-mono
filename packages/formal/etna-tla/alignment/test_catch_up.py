"""Observe A's own committed history during delayed delivery of two original blocks."""

from unittest import TestCase

import catch_up as replay
from roster_wire import index_stores
from test_roster_wire import ledgers


class TestCatchUp(TestCase):
    def setUp(self):
        self.stores = index_stores(ledgers())
        vote = replay.Vote(2, 4, 2, 1, 131, 130, 132, 2, 0, 3, 0, 0, 0, 0, 1)
        first = vote._replace(event=2, embedded=1, miss=2, prevote=2, checked=1)
        signed = first._replace(event=3, precommit=2)
        done = signed._replace(event=4, applied=131, seen_a=2)
        next_vote = vote._replace(height=132, applied=131)
        nil = next_vote._replace(event=3, precommit=3)
        last = nil._replace(event=4, applied=132, embedded=1, miss=0, seen_a=1)
        self.votes = (vote, first, signed, done, next_vote, nil, last)

    def test_observe_commit_even_if_no_proposal_was_delivered(self):
        rows = replay.join(self.stores, self.votes)
        self.assertEqual([r.snap for r in rows], [130, 130, 130, 131, 131, 131, 132])
        self.assertEqual([r.eff for r in rows], [4000, 4000, 4000, 4002, 4002, 4002, 4000])
        self.assertEqual(rows[-1].checked, 0)
        self.assertEqual(rows[-1].parent_a, 2)
        self.assertEqual(rows[-1].embedded, 1)

    def test_ignore_neither_parent_identity_nor_observed_bitmap(self):
        for i, change in ((3, {"miss": 0}), (3, {"height": 132}), (6, {"miss": 2}),
                          (4, {"applied": 130})):
            with self.subTest(i=i, change=change), self.assertRaises(SystemExit):
                votes = list(self.votes)
                votes[i] = votes[i]._replace(**change)
                replay.join(self.stores, votes)

    def test_distinct_controls_keep_the_correct_tip_but_change_delivery(self):
        key = 2, 4, 2
        rows = replay.join(self.stores, self.votes)
        bad = replay.controls({key: rows})
        self.assertEqual(len(set(bad)), len(bad))
        self.assertNotIn(rows, bad)
        self.assertIn(rows[:5] + rows[6:], bad)
        self.assertIn(rows[:5] + (rows[5]._replace(precommit=2), rows[6]), bad)
        self.assertIn(rows[:-1] + (rows[-1]._replace(embedded=2),), bad)
