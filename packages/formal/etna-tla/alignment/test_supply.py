"""Bound the handoff between the two staged Rust test suites."""

import unittest

import supply


class SupplyTest(unittest.TestCase):
    def test_send_only_the_scripted_replies(self):
        row = supply.Row(*range(len(supply.Row._fields)))
        trace = (row._replace(mode=3, step=11),
                 row._replace(mode=3, step=12, reply=3, checkpoint=1),
                 row._replace(mode=3, step=12, reply=0, checkpoint=3),
                 row._replace(mode=3, step=13))
        self.assertEqual(supply.actions({(3, 11, 12, 12, 13): trace}), [(3, [3, 0])])

    def test_incomplete_runs_are_distinct_inputs(self):
        self.assertIn((8, 11, 12, 12), supply.SCHEDULES)
        self.assertIn((9, 11, 12), supply.SCHEDULES)
        self.assertIn((3, 11, 12, 12, 13, 14, 14), supply.SCHEDULES)
        self.assertEqual(len(supply.SCHEDULES), 9)

    def test_no_early_release_or_lost_cached_proof(self):
        row = supply.Row(*([0] * len(supply.Row._fields)))
        first = row._replace(mode=3, step=11, status=2)
        revert = first._replace(step=12, reply=3, held=2, receipt=68, sends=1, checkpoint=1)
        landed = first._replace(step=12, receipt=69, sends=1, checkpoint=3, peer=2)
        trace = (first, revert, landed)
        controls = set(supply.controls({(3, 11, 12, 12): trace}))
        self.assertNotIn(trace, controls)
        self.assertIn((first, landed), controls)
        self.assertIn((first, revert._replace(held=0), landed), controls)
        self.assertIn((first, revert, landed._replace(proofs=1)), controls)
        self.assertIn((first, revert, landed._replace(peer=1)), controls)
        self.assertIn((first, revert, landed._replace(status=3)), controls)

    def test_reject_mixed_or_repeated_poll_logs(self):
        logs = [[i, [{"reply": r} for r in replies]]
                for i, replies in supply.REPLIES.items()]
        self.assertEqual(supply.check_polls(logs), logs)
        for bad in [logs[:-1], logs + [logs[0]], [[1, [{"reply": False}]], *logs[1:]],
                    [[1, [{"reply": 1}]], *logs[1:]], [[True, [{"reply": 0}]], *logs[1:]]]:
            with self.assertRaises(SystemExit):
                supply.check_polls(bad)
