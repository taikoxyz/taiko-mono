"""Checks for the two G1 release schedules and physical voter roles."""

from pathlib import Path
import unittest
from unittest.mock import patch

import recovery_catchup as catchup


def history(r):
    # Only the shapes matter here. TLC checks the actual values.
    return tuple(catchup.Row(r, k, 8, 4, 8, 4, 8, 8, 4, 31, 0, 0, 4, 8, 0, 0)
                 for k in range(r + 2))


class CatchupTests(unittest.TestCase):
    def test_reject_incomplete_and_spliced_runs(self):
        one, two = history(5), history(6)
        self.assertEqual(list(catchup.index([two, one])), [(6,), (5,)])
        for histories in ([one], [two], [one, one], [one, two, two], [one, two[::-1]],
                          [one, two[:-1]], [two, one[:-1] + two[6:7]],
                          [one, (*two[:2], *two[3:], two[-1])]):
            with self.assertRaises(SystemExit):
                catchup.index(histories)

    def test_one_control_per_field_and_omission(self):
        logs = catchup.index([history(5), history(6)])
        bad = list(catchup.controls(logs))
        self.assertEqual(len(bad), 240)
        self.assertEqual(len(bad), len(set(bad)))
        self.assertTrue(set(bad).isdisjoint(logs.values()))
        for rows in logs.values():
            for k, row in enumerate(rows):
                self.assertIn(rows[:k] + rows[k+1:], bad)
                for field in row._fields[1:]:
                    changed = row._replace(**{field: getattr(row, field) ^ 1})
                    self.assertIn(rows[:k] + (changed,) + rows[k+1:], bad)

    def test_only_release_goes_to_rust(self):
        for (r,) in sorted(catchup.index([history(6), history(5)])):
            for driven in (True, False):
                a = r - 4 if driven else 7 - r
                roles = f"ETNA-ROLES {a} {3-a}\n"
                with patch.object(catchup, "run_case", return_value=roles) as run, \
                        patch.object(catchup, "parse", return_value=[history(r)]):
                    observed = catchup.observe(Path("."), None, {}, r, driven=driven)
                    self.assertEqual(observed, history(r))
                    name, variable, inputs = run.call_args.args[-3:]
                    self.assertEqual(inputs, [r] if driven else None)
                    self.assertEqual(variable, "ETNA_JOINT_INPUTS")
                    self.assertEqual(name, "catchup::driven" if driven else catchup.NATIVE[r])

    def test_must_swap_roles_and_match_requested_run(self):
        for text, rows in (("ETNA-ROLES 2 1", [history(5)]), ("", [history(5)]),
                           ("ETNA-ROLES 1 2\nETNA-ROLES 1 2", [history(5)]),
                           ("ETNA-ROLES 1 2", [history(6)]),
                           ("ETNA-ROLES 1 2", [history(5), history(5)])):
            with patch.object(catchup, "run_case", return_value=text), \
                    patch.object(catchup, "parse", return_value=rows), self.assertRaises(SystemExit):
                catchup.observe(Path("."), None, {}, 5, driven=True)
