"""Check the schedule and message boundaries around stock consensus waits."""

import json
import unittest

from wait_vote import INPUTS, Row, controls, read_output


def encode(*traces):
    return "--- PASS: TestEtnaWait (0.02s)\n" + "".join(
        f"ETNA {json.dumps(trace)}\n" for trace in traces
    )


class TestWaitVote(unittest.TestCase):
    def setUp(self):
        self.key = (3, 2)
        self.trace = (
            Row(3, 2, 1, 42, 0, 0, 1, 1, 41, 0),
            Row(3, 2, 2, 42, 0, 1, 1, 1, 41, 0),
            Row(3, 2, 3, 42, 0, 1, 0, 0, 41, 0),
        )

    def test_require_all_power_and_call_combinations(self):
        self.assertEqual(set().union(*INPUTS.values()),
                         {(3, 2), (3, 3), (4, 2), (6, 0), (7, 0)})
        other = tuple(row._replace(power=3) for row in self.trace)
        expected = {self.key, (3, 3)}
        self.assertEqual(read_output(encode(other, self.trace), expected),
                         {self.key: self.trace, (3, 3): other})
        for output in (encode(), encode(self.trace), encode(self.trace, self.trace),
                       encode(self.trace, (*other[:-1], self.trace[-1])),
                       encode(self.trace, (other[0]._replace(mode=4), *other[1:])),
                       encode(self.trace, other, (other[0]._replace(mode=7),))):
            with self.subTest(output=output), self.assertRaises(SystemExit):
                read_output(output, expected)

    def test_only_explicit_pass_with_integral_rows_counts(self):
        for output in (encode(self.trace).replace("--- PASS", "--- SKIP"),
                       encode(self.trace).replace("TestEtnaWait ", "TestEtnaWaiting "),
                       encode(self.trace).replace("42,", "42.0,"),
                       encode(self.trace).replace("0,", "false,"),
                       encode(self.trace).replace("0,", "-1,"),
                       encode([self.trace[0][:-1]]), encode([])):
            with self.subTest(output=output), self.assertRaises(SystemExit):
                read_output(output, {self.key})

    def test_drain_must_follow_the_first_vote_in_the_original_round(self):
        bad = controls({self.key: self.trace})
        self.assertNotIn(self.trace, bad)
        self.assertEqual(len(bad), len(set(bad)))
        first, vote, drained = self.trace
        self.assertIn((first._replace(vote=1), vote, drained), bad)
        for fields in ({"round": 1}, {"vote": 2}, {"peer": 0}, {"timer": 0}):
            self.assertIn((first, vote._replace(**fields), drained), bad)
        self.assertIn((first, vote, drained._replace(peer=1)), bad)
        self.assertIn((first, vote), bad)

    def test_finalize_wait_can_follow_a_proposal_wait(self):
        both = (
            Row(7, 0, 1, 42, 0, 0, 0, 1, 41, 0),
            Row(7, 0, 2, 42, 0, 1, 0, 1, 41, 0),
            Row(7, 0, 4, 42, 0, 1, 0, 0, 41, 1),
            Row(7, 0, 5, 43, 0, 1, 0, 0, 42, 1),
        )
        bad = controls({(7, 0): both})
        self.assertIn(both[1:], bad)
        self.assertIn((*both[:2], both[-1]), bad)
        self.assertIn((*both[:2], both[2]._replace(applied=42), both[-1]), bad)
        self.assertIn((*both[:2], both[2]._replace(height=43), both[-1]), bad)
        self.assertIn((*both[:2], both[2]._replace(saved=0), both[-1]), bad)
        self.assertIn((*both[:2], both[2]._replace(timer=1), both[-1]), bad)
        self.assertIn((*both[:3], both[3]._replace(applied=41)), bad)

    def test_nil_vote_only_does_not_produce_an_empty_control(self):
        trace = (Row(4, 2, 2, 42, 0, 2, 0, 0, 41, 0),)
        bad = controls({(4, 2): trace})
        self.assertNotIn((), bad)
        self.assertIn((trace[0]._replace(vote=1),), bad)
