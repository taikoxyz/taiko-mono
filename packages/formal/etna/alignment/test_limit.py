"""Keep both L1 views distinct when the same unsigned proposal is rechecked."""

import unittest
from unittest.mock import patch

import limit


class TestLimit(unittest.TestCase):
    def setUp(self):
        initial = limit.Row(1, 4, 2, 1, 1, 132, 132, 128, 128, 128, 128, 128, 128, 0, 2, 2, 1, 3)
        included = initial._replace(event=2, included=129)
        split = included._replace(event=3, final_a=129, prepared=1, verdict_a=1, miss=1)
        both = split._replace(event=4, final_b=129, verdict_b=1)
        polled = both._replace(event=5, matched_a=129, matched_b=129)
        self.trace = (initial, included, split, both, polled)

    def test_driver_only_gets_the_four_inputs(self):
        expected = {(p, r, path, order) for p in (1, 2, 3) for r in (3, 4)
                    for path in range(1, 5) for order in (1, 2)}
        self.assertEqual(limit.INPUTS, expected)
        cases = [(self.trace[0]._replace(profile=p, route=r, path=k, order=o),)
                 for p, r, k, o in sorted(expected)]
        with patch("limit.tlc", return_value=cases), patch("limit.compare"), \
                patch("limit.replay", return_value=cases) as replay:
            limit.verify(None, None, False)
        self.assertEqual(len(replay.call_args_list), 2)
        self.assertIsNone(replay.call_args_list[0].args[2])
        self.assertEqual(set(replay.call_args_list[1].args[2]), expected)

    def test_delayed_finality_must_be_observable_before_convergence(self):
        bad = limit.controls({self.trace[0][:4]: self.trace})
        self.assertEqual(len(bad), len(set(bad)))
        self.assertNotIn(self.trace, bad)
        for i, fields in [(1, dict(prepared=1)), (2, dict(verdict_b=1)),
                          (2, dict(matched_a=129)), (3, dict(checkpoint=129)),
                          (4, dict(height_b=133)), (4, dict(miss=0))]:
            with self.subTest(i=i, fields=fields):
                row = self.trace[i]._replace(**fields)
                self.assertIn(self.trace[:i] + (row,) + self.trace[i + 1:], bad)
        self.assertIn(self.trace[:2] + self.trace[3:], bad)
