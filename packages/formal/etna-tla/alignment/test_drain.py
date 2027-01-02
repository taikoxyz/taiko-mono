"""Verify input order and controls for replay after a delayed prevote."""

import unittest

from drain import INPUTS, Row, controls, index


class TestDrain(unittest.TestCase):
    def setUp(self):
        # Stale timer, B first, then A, with the peer precommit first.
        self.key = (2, 1, 3, 2, 6, 5)
        self.trace = (
            Row(2, 0, 0, 4, 0, 0, 0, 0, 0, 41),
            Row(2, 1, 0, 4, 0, 0, 0, 0, 0, 41),
            Row(2, 3, 0, 4, 2, 0, 0, 0, 0, 41),
            Row(2, 2, 0, 5, 3, 0, 0, 0, 0, 41),
            Row(2, 4, 0, 6, 3, 1, 0, 0, 0, 41),
            Row(2, 6, 0, 6, 3, 1, 2, 0, 0, 41),
            Row(2, 5, 0, 6, 3, 1, 3, 1, 0, 41),
            Row(2, 7, 1, 3, 3, 1, 3, 0, 0, 41),
        )

    def test_timeout_after_prevote_is_an_output(self):
        self.assertEqual(len(INPUTS), 24)
        self.assertIn(self.key, INPUTS)
        self.assertIn((3, 2, 1, 3, 5, 6), INPUTS)
        self.assertEqual(index([self.trace], {self.key}), {self.key: self.trace})
        shorter = self.trace[:4] + self.trace[5:]
        self.assertEqual(index([shorter], {self.key}), {self.key: shorter})

    def test_duplicate_changed_or_unexpected_input_fails(self):
        trace = self.trace
        for traces in ([], [()], [trace, trace], [trace[1:]],
                       [trace[:2] + trace[3:]], [trace[:2] + trace[1:]],
                       [trace[:-1] + (trace[-1]._replace(power=3),)],
                       [trace[:2] + (trace[2]._replace(action=99),) + trace[3:]]):
            with self.subTest(traces=traces), self.assertRaises(SystemExit):
                index(traces, {self.key})

    def test_exact_two_thirds_does_not_precommit_on_the_peer_alone(self):
        tr = self.trace
        bad = controls({self.key: tr})
        self.assertEqual(len(bad), len(set(bad)))
        self.assertNotIn(tr, bad)
        self.assertIn(tr[:4] + tr[5:], bad)
        self.assertIn(tr[:-1], bad)
        for i, fields in [(2, {"signed": 1}), (3, {"phase": 6}),
                          (5, {"waiting": 1}), (7, {"round": 0})]:
            self.assertIn((*tr[:i], tr[i]._replace(**fields), *tr[i + 1:]), bad)
