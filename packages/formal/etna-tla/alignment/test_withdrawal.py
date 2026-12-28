"""Disjoint schedules for the L2 delivery and withdrawal comparison."""

import os
import unittest
from unittest.mock import patch

import withdrawal as runner


def schedule(mode):
    withdraw = 6 if mode in (5, 6) else 5
    route = (mode - 1) % 4
    commands = [
        [(0, 3), (1, 2), (1, withdraw)],
        [(0, 2), (0, 3), (1, 4), (1, withdraw)],
        [(0, 2), (0, 3), (1, withdraw), (1, 4)],
        [(0, 2), (0, 3), (2, 4), (2, withdraw)],
    ][route]
    return tuple(runner.Row(mode, step, slot, action, *([0] * 12))
                 for step, (slot, action) in enumerate([(0, 1), *commands], 1))


class Withdrawal(unittest.TestCase):
    def test_independent_routes_and_rates(self):
        self.assertEqual(runner.NATIVE | runner.DRIVEN, set(range(1, 9)))
        self.assertFalse(runner.NATIVE & runner.DRIVEN)
        for modes in (runner.DRIVEN, runner.NATIVE):
            logs = runner.index([schedule(i) for i in modes], modes)
            self.assertEqual(sum(map(len, logs.values())), 19)
            self.assertEqual({(i-1) % 4 for i in modes}, set(range(4)))
            self.assertEqual(sum(i > 4 for i in modes), 2)

    def test_reject_wrong_call_order_and_partial_histories(self):
        logs = [schedule(i) for i in sorted(runner.NATIVE)]
        a = logs[0]
        for invalid in ((), a[:-1], a[:1]+a, a[:1]+(a[1]._replace(step=4),)+a[2:],
                        (a[0]._replace(mode=4),)+a[1:], a[:3]+(a[3]._replace(action=5),)+a[4:],
                        a[:-1]+(a[-1]._replace(slot=2),)):
            with self.assertRaises(SystemExit):
                runner.index([invalid, *logs[1:]], runner.NATIVE)
        for incomplete in (logs[1:], logs + logs[:1]):
            with self.assertRaises(SystemExit):
                runner.index(incomplete, runner.NATIVE)

    def test_only_inputs_cross_into_forge(self):
        with patch.dict(os.environ, {"ETNA_WITHDRAW_STEPS": "leftover"}):
            self.assertNotIn("ETNA_WITHDRAW_STEPS", runner.environment(None))
            logs = {i: schedule(i) for i in runner.DRIVEN}
            expected = [str(v) for i in sorted(logs) for row in logs[i] for v in row[:4]]
            changed = {i: tuple(row._replace(sink=9, last=8, outcome=7) for row in rows)
                       for i, rows in logs.items()}
            for model in (logs, changed):
                self.assertEqual(runner.environment(model)["ETNA_WITHDRAW_STEPS"].split(","), expected)

    def test_every_observed_field_and_intermediate_step_is_checked(self):
        logs = {i: schedule(i) for i in runner.NATIVE}
        controls = set(runner.controls(logs))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i]+rows[i+1:], controls)
                for field in row._fields:
                    changed = row._replace(**{field: getattr(row, field) + 1})
                    self.assertIn(rows[:i]+(changed,)+rows[i+1:], controls)
