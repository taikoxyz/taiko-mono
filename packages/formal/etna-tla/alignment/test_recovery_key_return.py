"""Two equally old signers can take different paths back into consensus."""

import json
from pathlib import Path
import unittest
from unittest.mock import patch

import recovery_key_return as keys


def history(depth, end):
    pair, lone = ((12, 8), (5, 1))[depth]
    receipt = 3 if depth == 0 else 1
    return (
        keys.Row(depth, end, 0, 12, 10, receipt, 6, 10, pair, pair, 8, 4, 3, 8, 0, 0, 0, 0, 3, 0, 0),
        keys.Row(depth, end, 1, 16, 14, receipt, end, 10, pair, pair, 8, 4, 3, 8, 0, 0, 0, 0, 3, lone, 0),
        keys.Row(depth, end, 2, 16, 14, receipt, end, 10, pair, pair, 8, 4, 3, 8, 8, end,
                 8 if end == 8 else 0, 0, 3, 0, 0),
        keys.Row(depth, end, 3, 16, 14, receipt, end, end+4, pair, pair, end+4, end, pair, end+4,
                 0, end, end, 1 if end == 8 else 2, pair, 0, 0),
    )


def output(rows, driven=False):
    first = rows[0]
    roles = (3, 2, 1, 0) if driven else (0, 1, 2, 3)
    slot = roles[2]
    observed = [[p, 11, 2, rows[1].prevotes, 0] for p in range(4) if p != slot]
    return (f"ETNA-WORKSPACE {Path('crates/lander').resolve()}\n"
            f"ETNA-WAIT {json.dumps([observed, observed])}\n"
            f"ETNA-SYNC {slot} {first.end+4} true false\n"
            f"ETNA-ROSTER {' '.join(map(str, roles))}\n"
            f"ETNA {json.dumps([r[:-2] for r in rows])}\n"
            "test result: ok. 1 passed; 0 failed; 0 ignored;\n")


class KeyReturnTest(unittest.TestCase):
    def setUp(self):
        self.runs = {(d, h): history(d, h) for d in (0, 1) for h in (8, 9)}

    def test_grid_and_phase_order(self):
        all_rows = list(self.runs.values())
        self.assertEqual(keys.index(all_rows), self.runs)
        for i, rows in enumerate(all_rows):
            others = all_rows[:i] + all_rows[i+1:]
            for new in [others, all_rows + [rows], others + [rows[::-1]],
                        others + [rows[:-1] + (rows[-1]._replace(end=7),)]]:
                with self.assertRaises(SystemExit):
                    keys.index(new)
            for j in range(4):
                with self.assertRaises(SystemExit):
                    keys.index(others + [rows[:j] + rows[j+1:]])

    @patch.object(keys, "run_case")
    def test_each_direction_supplies_only_the_plan(self, run):
        for (depth, end), rows in self.runs.items():
            for driven in (False, True):
                run.return_value = output(rows, driven)
                self.assertEqual(keys.observe(Path("."), "bin", {}, (depth, end), driven=driven), rows)
                case, variable, schedule = run.call_args.args[-3:]
                label = ("equal" if end == 8 else "ahead") + ("_keep" if not depth else "_replace_one")
                self.assertEqual(case, "views::roster::offline::key_return::" + ("driven" if driven else label))
                self.assertEqual(variable, "ETNA_JOINT_INPUTS")
                self.assertEqual(schedule, [depth, end] if driven else None)

    @patch.object(keys, "run_case")
    def test_wait_sync_and_roles_belong_to_this_run(self, run):
        rows = history(1, 9)
        text = output(rows)
        lines = text.splitlines(keepends=True)
        for i in (1, 2, 3):
            for change in ("", 2 * lines[i]):
                run.return_value = text.replace(lines[i], change)
                with self.assertRaises(SystemExit):
                    keys.observe(Path("."), "bin", {}, (1, 9))
        for bad in (output(rows, True), output(history(1, 8)), output(history(0, 9)),
                    text.replace("2 13 true false", "2 12 true false"),
                    text.replace("2 13 true false", "2 13 true true"),
                    text.replace("2 13 true false", "1 13 true false"),
                    text.replace(lines[1]+lines[2], lines[2]+lines[1]),
                    text.replace("0 1 2 3", "3 1 2 0")):
            run.return_value = bad
            with self.assertRaises(SystemExit):
                keys.observe(Path("."), "bin", {}, (1, 9))

    def test_same_info_different_trust_different_launch(self):
        controls = list(keys.controls(self.runs))
        self.assertEqual(len(controls), len(set(controls)))
        self.assertTrue(set(controls).isdisjoint(self.runs.values()))
        for (depth, end), rows in self.runs.items():
            adjacent = self.runs[depth, 8 if end == 9 else 9]
            self.assertEqual(rows[2].info, adjacent[2].info)
            for phase, field, alternate in (
                (1, "prevotes", 4), (2, "matched", adjacent[2].matched),
                (3, "route", adjacent[3].route), (3, "voters", 3),
            ):
                changed = rows[phase]._replace(**{field: alternate})
                self.assertIn(rows[:phase]+(changed,)+rows[phase+1:], controls)
