"""Link each committed observation to its actual ancestor and header."""

import unittest
from contextlib import redirect_stdout
from io import StringIO
from unittest.mock import patch

import ahead
from test_roster_wire import ledgers
from roster_wire import index_stores


class TestAhead(unittest.TestCase):
    def setUp(self):
        self.stores = index_stores(ledgers())
        self.y = ahead.Vote(2, 4, 2, 3, 0, 1, 130, 0, 0, 129, 0, 0, 0, 3, 0, 0, 0, 3)
        self.one = self.y._replace(event=10, peer_applied=131, child=131, embedded=1, miss=2,
                                   prevotes=2, precommits=2, seen_b=1)
        self.checking = self.one._replace(event=8, child=132, miss=0, precommits=0, seen_b=0)
        self.two = self.one._replace(child=132, peer_applied=132, miss=0)

    def test_branch_changes_at_commit_and_not_at_the_new_header(self):
        waiting = self.y._replace(event=2, peer_applied=129)
        votes = [waiting, self.y, self.one, self.checking, self.two, self.two._replace(event=4)]
        rows = ahead.join(self.stores, votes)
        self.assertEqual([r.snap for r in rows], [129, 130, 131, 131, 132, 132])
        self.assertEqual([r.eff for r in rows], [4000, 4000, 4002, 4002, 4000, 4000])

    def test_no_cross_branch_or_stale_header_for_132(self):
        for votes in [[self.y, self.one._replace(miss=0), self.two],
                      [self.y, self.one, self.two._replace(child=131)],
                      [self.y, self.two], [self.y, self.one, self.two._replace(miss=1)]]:
            with self.subTest(votes=votes), self.assertRaises(SystemExit):
                ahead.join(self.stores, votes)

    def test_schedules_do_not_supply_the_applied_heights_or_bitmaps(self):
        self.assertEqual(ahead.INPUTS, {(p, r, n) for p in (1, 2, 3) for r in (3, 4) for n in (1, 2)})
        for profile in (1, 2, 3):
            with self.subTest(profile=profile):
                start = self.y._replace(profile=profile)
                child = self.one._replace(profile=profile, miss=profile % 3)
                tip = self.two._replace(profile=profile, miss=int(profile == 1))
                rows = ahead.join(self.stores, [start, child, tip])
                initial = 2000 * profile
                self.assertEqual([r.eff for r in rows], [initial, initial + child.miss, initial + tip.miss])

    def test_reverse_check_keeps_positives_and_rejects_a_late_mismatch(self):
        history = (self.y, self.one)
        logs = {(2, 4, 2): history}
        bad = [(self.y, self.one._replace(miss=x)) for x in (4, 5, 6)]
        with patch("restart.tlc", side_effect=[{history}, {history, bad[-1]}]) as check:
            with redirect_stdout(StringIO()), self.assertRaises(SystemExit):
                ahead.compare(None, "RosterWait", "AheadTrace", ahead.Vote, logs, logs, logs,
                              lambda _: bad, False, control_batch=2)
            self.assertEqual([set(call.args[2]) for call in check.call_args_list],
                             [{history, bad[0], bad[1]}, {history, bad[2]}])
