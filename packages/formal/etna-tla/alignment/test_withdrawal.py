"""Disjoint schedules for the L2 delivery and withdrawal comparison."""

import json
import os
import unittest
from pathlib import Path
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


def output(modes, paused=False, error=None):
    tests = {}
    label = "WITHDRAW_PAUSED" if paused else "WITHDRAW"
    for i, mode in enumerate(sorted(modes), 1):
        lines = [label + " 0x" + "".join(f"{x:064x}" for x in row) for row in schedule(mode)]
        if i == 1:
            if error == "partial":
                lines.pop(1)
            elif error == "changed":
                lines[1] = lines[1][:-1] + "1"
        tests[f"test_withdrawal{i}()"] = {"status": "Success", "decoded_logs": lines}
    return json.dumps({"alignment/WithdrawalTrace.t.sol:WithdrawalTraceTest": {"test_results": tests}})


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

    @patch.dict(os.environ, {"ETNA_WITHDRAW_STEPS": "stale", "ETNA_STAKING_PAUSED": "stale"})
    def test_same_withdrawal_routes_while_paused(self):
        for modes in (runner.NATIVE, runner.DRIVEN):
            logs = {mode: schedule(mode) for mode in modes}
            model = None if modes == runner.NATIVE else logs
            with patch("bond.run", side_effect=[output(modes), output(modes, True)]) as run:
                self.assertEqual(runner.observe(Path("."), model), logs)
            envs = [call.kwargs["env"] for call in run.call_args_list]
            self.assertEqual([env["ETNA_STAKING_PAUSED"] for env in envs], ["false", "true"])
            steps = runner.environment(model).get("ETNA_WITHDRAW_STEPS")
            self.assertEqual([env.get("ETNA_WITHDRAW_STEPS") for env in envs], [steps, steps])
            for error in ("absent", "partial", "changed"):
                pair = [output(modes), output(modes, error != "absent", error)]
                with self.subTest(modes=modes, error=error), patch("bond.run", side_effect=pair), \
                        self.assertRaises(SystemExit):
                    runner.observe(Path("."), model)
