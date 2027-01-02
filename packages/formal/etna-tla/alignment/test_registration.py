"""Check schedule coverage and the registration trace's input boundary."""

import os
import unittest
from unittest.mock import patch

import registration as runner


def schedule(mode):
    keep = mode % 2
    rate = 1000 if mode <= 2 else 10000
    return tuple(runner.Row(mode, step, keep, 1760100000 - 1 + keep, rate,
                            *([0] * (len(runner.Row._fields) - 5))) for step in range(1, 7))


class Registration(unittest.TestCase):
    def test_disjoint_routes_and_rates(self):
        self.assertEqual(runner.DRIVEN | runner.NATIVE, set(range(1, 5)))
        self.assertFalse(runner.DRIVEN & runner.NATIVE)
        for modes in (runner.DRIVEN, runner.NATIVE):
            logs = runner.index([schedule(m) for m in modes], modes)
            self.assertEqual({rows[0].keep for rows in logs.values()}, {0, 1})
            self.assertEqual({rows[0].bps for rows in logs.values()}, {1000, 10000})

    def test_reject_wrong_inputs_and_incomplete_histories(self):
        a, b = map(schedule, sorted(runner.DRIVEN))
        for invalid in ([a], [a, a], [(), b], [a[1:], b], [a[::-1], b]):
            with self.assertRaises(SystemExit):
                runner.index(invalid, runner.DRIVEN)
        for field in runner.Row._fields[:5]:
            bad = b[3]._replace(**{field: getattr(b[3], field) + 1})
            with self.subTest(field=field), self.assertRaises(SystemExit):
                runner.index([a, b[:3]+(bad,)+b[4:]], runner.DRIVEN)

    @patch.dict(os.environ, {"ETNA_REGISTRATIONS": "leftover"})
    def test_only_initial_plan_crosses_into_forge(self):
        self.assertNotIn("ETNA_REGISTRATIONS", runner.environment(None))
        logs = {m: tuple(r._replace(escrow=99) for r in schedule(m)) for m in runner.DRIVEN}
        self.assertEqual(runner.environment(logs)["ETNA_REGISTRATIONS"],
                         "1,1,1760100000,1000,4,0,1760099999,10000")

    def test_reverse_controls_cover_every_row_and_field(self):
        logs = {m: schedule(m) for m in runner.NATIVE}
        bad = set(runner.controls(logs))
        self.assertEqual(len(bad), 12 * (len(runner.Row._fields) + 1))
        for trace in logs.values():
            for i, row in enumerate(trace):
                self.assertIn(trace[:i]+trace[i+1:], bad)
                for field, value in row._asdict().items():
                    changed = row._replace(**{field: value + 1})
                    self.assertIn(trace[:i]+(changed,)+trace[i+1:], bad)
