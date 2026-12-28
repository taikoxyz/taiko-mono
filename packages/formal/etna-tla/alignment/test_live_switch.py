"""Check the real-EL switch schedules independently of TLC and the runner."""

import unittest
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import live_switch as live


def sample(start, stale, early):
    """Expected stable observations on the disposable single-validator network."""
    rows = []
    for event in range(1, 9):
        if event == 7 and not early:
            continue
        switched = event >= 3
        running = event in {4, 5, 7, 8}
        sealed = event == 8 or (event == 6 and not early)
        finalized = start + 2 if sealed else start if switched else 0
        included = start + 2 if event >= 5 else start if event >= 2 else 0
        el = start + (stale if event < 4 else (4 if event == 8 else 2))
        rows.append(live.Row(start, stale, early, event, included, finalized,
                             start + 1 if switched else 0, el, stale if event < 4 else 0,
                             el if running else 0, *(3 * [finalized if running else 0]),
                             start + 1 if running else 0, start if included else 0,
                             int(included > start), int(event >= 7)))
    return tuple(rows)


class SwitchTests(unittest.TestCase):
    def test_disjoint_schedules_cover_both_starts_and_restart_orders(self):
        keys = set(product((1, 2), (0, 1), (0, 1)))
        self.assertFalse(live.DRIVEN.intersection(live.NATIVE))
        self.assertEqual(keys, live.DRIVEN.union(live.NATIVE))
        for group in [live.DRIVEN, live.NATIVE]:
            logs = live.index([sample(*key) for key in group], group)
            self.assertEqual(sum(map(len, logs.values())), 30)
            for start, stale in product((1, 2), (0, 1)):
                self.assertEqual(sum(k[:2] == (start, stale) for k in logs), 1)

    def test_no_stale_early_or_missing_restart_rows(self):
        rows = sample(1, 1, 1)
        other = sample(2, 0, 1)
        for bad in [(), rows[:1] + other[1:], rows[:-1], rows[:6] + rows[7:],
                    rows[1:] + rows[:1], rows[:2] + rows[1:]]:
            with self.assertRaises(SystemExit):
                live.index([bad], {(1, 1, 1)})
        for bad in [[], [rows, rows], [other]]:
            with self.assertRaises(SystemExit):
                live.index(bad, {(1, 1, 1)})

    def test_reverse_inputs_do_not_come_from_the_model(self):
        with patch.object(live, "run_case") as run_case, patch.object(live, "parse") as parse:
            parse.side_effect = [[sample(*key)] for key in live.NATIVE]
            self.assertEqual(set(live.observe(Path("."), "exe", {})), set(live.NATIVE))
            self.assertEqual([call.args[3] for call in run_case.call_args_list],
                             ["live_switch::" + name for name in live.NATIVE.values()])
            self.assertTrue(all(call.args[5] is None for call in run_case.call_args_list))
            run_case.reset_mock()
            model = {key: sample(*key) for key in live.DRIVEN}
            parse.side_effect = [[model[key]] for key in sorted(model)]
            self.assertEqual(live.observe(Path("."), "exe", {}, model), model)
            self.assertEqual([call.args[5] for call in run_case.call_args_list], sorted(model))

    def test_no_undeclared_revision_substitution(self):
        with TemporaryDirectory() as d:
            client = Path(d)
            harness = client / "crates/test-harness/src"
            harness.mkdir(parents=True)
            (harness / "lib.rs").write_text("")
            (harness / "boot.rs").write_text("// missing original Engine options")
            with self.assertRaisesRegex(SystemExit, "boot.rs"):
                live.configure(client)

    def test_observation_controls_are_distinct_and_include_the_held_landing(self):
        logs = {key: sample(*key) for key in live.NATIVE}
        controls = list(live.controls(logs))
        self.assertEqual(len(controls), len(set(controls)))
        self.assertFalse(set(controls).intersection(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], controls)
                for field in ("included", "finalized", "initial", "old", "trusted", "parent", "comet", "renewed"):
                    self.assertIn(live.changed(rows, i, **{field: getattr(row, field) ^ 1}), controls)


if __name__ == "__main__":
    unittest.main()
