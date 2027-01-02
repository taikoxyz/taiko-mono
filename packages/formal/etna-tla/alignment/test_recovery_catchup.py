"""Checks for the four G1 release schedules and physical voter roles."""

from pathlib import Path
import unittest
from unittest.mock import patch

import recovery_catchup as catchup


def history(r):
    # Only the shapes matter here. TLC checks the actual values.
    return tuple(catchup.Row(r, k, 8, 4, 8, 4, 8, 8, 4, 31, 0, 0, 4, 4, 8, 0, 0, 0)
                 for k in range(r + 2))


def rejoined(release, safe):
    rows = history(release)
    i = release - 1
    return rows[:i] + (rows[i]._replace(safe=safe),) + rows[i+1:]


class CatchupTests(unittest.TestCase):
    def test_match_timing_changes_only_one_tag(self):
        fixed = [rejoined(r, r+4) for r in (5, 6, 8)]
        early, late = rejoined(9, 13), rejoined(9, 3)
        grid = catchup.grid([*fixed, early, late])
        for alternative in (early, late):
            observed = catchup.index([*fixed, alternative])
            self.assertEqual(catchup.select(grid, observed), observed)
        invalid = catchup.index([*fixed, rejoined(9, 0)])
        with self.assertRaises(SystemExit):
            catchup.select(grid, invalid)
        # Selecting on safe must never replace another output with its actual value.
        changed = late[:8] + (late[8]._replace(route=4),) + late[9:]
        actual = catchup.index([*fixed, changed])
        self.assertEqual(catchup.select(grid, actual)[(9,)], late)
        for broken in ([], [()], [late, late], [changed], [rejoined(9, 0)],
                       [late[:-1]], [late[:7] + early[6:7] + late[8:]], [history(1)]):
            with self.subTest(rows=broken), self.assertRaises(SystemExit):
                catchup.grid([*fixed, early, *broken])

    def test_reject_incomplete_and_spliced_runs(self):
        one, two, equal, ahead = map(history, (5, 6, 8, 9))
        complete = [ahead, equal, two, one]
        self.assertEqual(list(catchup.index(complete)), [(9,), (8,), (6,), (5,)])
        for i, rows in enumerate(complete):
            for broken in ([], [rows, rows], [rows[::-1]], [rows[:-1]], [history(7)],
                           [rows[:-1] + complete[i-1][-1:]],
                           [(*rows[:2], *rows[3:], rows[-1])]):
                with self.subTest(case=rows[0].release), self.assertRaises(SystemExit):
                    catchup.index(complete[:i] + broken + complete[i+1:])

    def test_one_control_per_field_and_omission(self):
        logs = catchup.index(map(history, (5, 6, 8, 9)))
        self.assertEqual(catchup.Row._fields[-6:],
                         ("target", "trusted", "comet", "route", "confirmed", "voters"))
        bad = list(catchup.controls(logs))
        self.assertEqual(len(bad), 648)
        self.assertEqual(len(bad), len(set(bad)))
        self.assertTrue(set(bad).isdisjoint(logs.values()))
        for rows in logs.values():
            for k, row in enumerate(rows):
                self.assertIn(rows[:k] + rows[k+1:], bad)
                for field in row._fields[1:]:
                    changed = row._replace(**{field: getattr(row, field) ^ 1})
                    self.assertIn(rows[:k] + (changed,) + rows[k+1:], bad)

    def test_only_release_goes_to_rust(self):
        for r, actor in ((5, 1), (6, 2), (8, 1), (9, 2)):
            for driven in (True, False):
                a = actor if driven else 3 - actor
                roles = f"ETNA-ROLES {a} {3-a}\n"
                if r == 9:
                    roles += "ETNA-FCU 9 13 14\nETNA-FCU 13 3 14\n"
                with patch.object(catchup, "run_case", return_value=roles) as run, \
                        patch.object(catchup, "parse", return_value=[history(r)]):
                    observed = catchup.observe(Path("."), None, {}, r, driven=driven)
                    self.assertEqual(observed, history(r))
                    name, variable, inputs = run.call_args.args[-3:]
                    self.assertEqual(inputs, [r] if driven else None)
                    self.assertEqual(variable, "ETNA_JOINT_INPUTS")
                    self.assertEqual(name, "catchup::driven" if driven else catchup.NATIVE[r])

    def test_both_controlled_replays_required_only_beyond_head(self):
        for release, lines in ((9, ""), (9, "ETNA-FCU 9 13 14"),
                               (9, "ETNA-FCU 9 13 14\nETNA-FCU 13 13 14"),
                               (9, "ETNA-FCU 9 13 14\nETNA-FCU 13 3 3"),
                               (6, "ETNA-FCU 9 13 14\nETNA-FCU 13 3 14")):
            with patch.object(catchup, "run_case", return_value="ETNA-ROLES 1 2\n" + lines), \
                    patch.object(catchup, "parse", return_value=[history(release)]), \
                    self.assertRaisesRegex(SystemExit, "controlled safe tags"):
                catchup.observe(Path("."), None, {}, release)

    def test_must_swap_roles_and_match_requested_run(self):
        for text, rows in (("ETNA-ROLES 2 1", [history(5)]), ("", [history(5)]),
                           ("ETNA-ROLES 1 2\nETNA-ROLES 1 2", [history(5)]),
                           ("ETNA-ROLES 1 2", [history(6)]),
                           ("ETNA-ROLES 1 2", [history(5), history(5)])):
            with patch.object(catchup, "run_case", return_value=text), \
                    patch.object(catchup, "parse", return_value=rows), self.assertRaises(SystemExit):
                catchup.observe(Path("."), None, {}, 5, driven=True)
