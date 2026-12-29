"""Keep signing-service inputs independent of the observed FilePV outcome."""

import unittest

import key_retry as retry
import sensitivity


class KeyRetryTest(unittest.TestCase):
    def test_schedules_include_every_refusal_cut_and_a_cached_precommit(self):
        self.assertIn(retry.MODULE, sensitivity.BASELINES)
        self.assertEqual(retry.DRIVEN, {(0, 0, 0), (1, 1, 0), (1, 1, 1),
                                       (2, 1, 0), (2, 1, 1), (2, 2, 1), (3, 1, 0)})
        self.assertEqual(retry.NATIVE - retry.DRIVEN, {(1, 2, 0), (1, 2, 1), (1, 2, 2),
                                                       (2, 2, 0), (2, 2, 2), (3, 2, 0)})

    def test_remove_reorder_or_mix_service_observations(self):
        key = (2, 2, 1)
        trace = tuple(retry.Row(*key, *row) for row in (
            (1, 1, 0, 0), (2, 1, 2, 0), (4, 1, 2, 0),
            (5, 1, 2, 1), (2, 1, 4, 0), (3, 2, 5, 1),
        ))
        self.assertEqual(retry.index([trace], {key}), {key: trace})
        wrong_cut = trace[:1] + (trace[1]._replace(cut=2),) + trace[2:]
        reordered = trace[:2] + trace[3:4] + trace[2:3] + trace[4:]
        for inputs in ([], [()], [trace, trace], [trace[:-1]], [wrong_cut], [reordered]):
            with self.subTest(inputs=inputs), self.assertRaises(SystemExit):
                retry.index(inputs, {key})

    def test_controls_distinguish_saved_votes_from_service_calls(self):
        key = (3, 1, 0)
        trace = tuple(retry.Row(*key, *row) for row in (
            (1, 1, 0, 0), (3, 2, 2, 1), (4, 2, 2, 0), (2, 2, 3, 0), (5, 2, 4, 1),
        ))
        controls = set(retry.controls(retry.index([trace], {key})))
        self.assertNotIn(trace, controls)
        self.assertIn(trace[:-2] + (trace[-1]._replace(calls=2),), controls)
        for i in range(len(trace)):
            self.assertIn(trace[:i] + trace[i + 1:], controls)
            for name in ("saved", "calls", "reply"):
                self.assertTrue(any(len(other) == len(trace) and
                                    getattr(other[i], name) != getattr(trace[i], name)
                                    for other in controls), (i, name))
