"""Check the boundaries between app publication and stock consensus state."""

import unittest

from wait_wire import INPUTS, Row, controls, index


class TestWaitWire(unittest.TestCase):
    def setUp(self):
        self.trace = (
            Row(7, 1, 0, 41, 2, 100, 0, 0, 0, 41),
            Row(7, 2, 1, 41, 0, 100, 0, 0, 0, 41),
            Row(7, 3, 0, 41, 0, 100, 1, 0, 0, 41),
            Row(7, 4, 0, 41, 2, 100, 3, 1, 0, 41),
            Row(7, 5, 1, 41, 1, 100, 3, 1, 0, 41),
            Row(7, 6, 0, 41, 1, 100, 3, 1, 1, 41),
            Row(7, 7, 1, 42, 0, 101, 3, 1, 1, 41),
            Row(7, 8, 0, 42, 0, 101, 3, 1, 1, 42),
        )

    def test_only_one_input_is_sent_to_the_client(self):
        self.assertEqual(set().union(*INPUTS.values()), {(i,) for i in range(1, 8)})
        self.assertEqual(index([self.trace], {(7,)}), {(7,): self.trace})
        for histories in ([], [()], [self.trace, self.trace],
                          [(*self.trace[:2], self.trace[2]._replace(mode=6))]):
            with self.subTest(histories=histories), self.assertRaises(SystemExit):
                index(histories, {(7,)})

    def test_stores_and_waits_have_distinct_effects(self):
        bad = controls({(7,): self.trace})
        self.assertEqual(len(set(bad)), len(bad))
        self.assertNotIn(self.trace, bad)
        for i, row in enumerate(self.trace):
            self.assertIn(self.trace[:i] + self.trace[i + 1:], bad)
        for i, fields in [(0, {"signed": 1}), (1, {"result": 2}), (2, {"signed": 2}),
                          (3, {"saved": 0}), (4, {"pending": 0}), (5, {"response": 0}),
                          (5, {"app": 42}), (6, {"anchor": 100}), (6, {"comet": 42}),
                          (7, {"comet": 41})]:
            self.assertIn((*self.trace[:i], self.trace[i]._replace(**fields),
                           *self.trace[i + 1:]), bad)

    def test_reject_before_the_first_vote(self):
        reject = (Row(4, 2, 2, 41, 0, 100, 0, 0, 0, 41),
                  Row(4, 3, 0, 41, 0, 100, 2, 0, 0, 41))
        bad = controls({(4,): reject})
        self.assertIn((reject[0], reject[1]._replace(signed=1)), bad)
        self.assertIn((reject[0]._replace(result=1), reject[1]), bad)
        self.assertIn((reject[0], reject[1]._replace(response=1)), bad)
        self.assertIn(reject + (self.trace[4]._replace(mode=4),), bad)
