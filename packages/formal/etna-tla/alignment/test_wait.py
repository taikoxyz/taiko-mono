"""Guard the mapping from client inputs to complete proposal and decision histories."""

import unittest

from wait import INPUTS, Row, controls, index


class WaitTest(unittest.TestCase):
    def setUp(self):
        # A processes X, waits and eventually accepts. Comet supplies a cold Y.
        self.key = (3, 3)
        self.trace = (
            Row(3, 1, 3, 1, 0, 41, 0, 100),
            Row(3, 2, 3, 1, 1, 41, 0, 100),
            Row(3, 4, 3, 2, 1, 42, 2, 100),
        )

    def test_inputs_only_identify_local_dependencies_and_delivery(self):
        self.assertEqual([len(i) for i in INPUTS.values()], [13, 1, 1])
        self.assertEqual(index([self.trace], {self.key}), {self.key: self.trace})
        other = tuple(row._replace(route=2) for row in self.trace)
        self.assertEqual(len(index([self.trace, other], {(3, 2), self.key})), 2)

    def test_missing_duplicate_extra_and_mixed_inputs_fail(self):
        for histories in ([], [()], [self.trace, self.trace],
                          [self.trace, (self.trace[0]._replace(mode=4),)],
                          [(*self.trace[:-1], self.trace[-1]._replace(route=2))],
                          [(*self.trace[:-1], self.trace[-1]._replace(mode=2))]):
            with self.subTest(histories=histories), self.assertRaises(SystemExit):
                index(histories, {self.key})

    def test_controls_distinguish_wait_and_cold_replay_from_the_same_end_state(self):
        variants = controls({self.key: self.trace})
        self.assertEqual(len(set(variants)), len(variants))
        self.assertNotIn(self.trace, variants)
        self.assertIn(self.trace[1:], variants)
        self.assertIn((self.trace[0], self.trace[1]._replace(result=2), self.trace[2]), variants)
        self.assertIn(self.trace[:2] + (self.trace[1]._replace(subject=2), self.trace[2]), variants)
        self.assertIn(self.trace[:2] + (self.trace[2]._replace(selected=1),), variants)

    def test_each_wait_must_be_necessary(self):
        both = (
            Row(7, 1, 1, 1, 0, 41, 0, 100),
            Row(7, 2, 1, 1, 1, 41, 0, 100),
            Row(7, 3, 1, 1, 0, 41, 0, 100),
            Row(7, 4, 1, 1, 1, 42, 1, 101),
        )
        variants = controls({(7, 1): both})
        self.assertIn(both[1:], variants)
        self.assertIn(both[:2] + both[3:], variants)
        self.assertIn(both[:2] + (both[2]._replace(disk=42), both[3]), variants)

    def test_inconclusive_l1_is_distinct_from_a_pending_el_call(self):
        direct = (Row(5, 2, 3, 1, 2, 41, 0, 100), Row(5, 4, 3, 2, 1, 42, 2, 100))
        bad = controls({(5, 3): direct})
        self.assertIn((direct[0]._replace(event=1, result=0), *direct), bad)
        self.assertIn((direct[0], direct[1]._replace(event=3, result=0, disk=41, selected=0),
                       direct[1]), bad)
