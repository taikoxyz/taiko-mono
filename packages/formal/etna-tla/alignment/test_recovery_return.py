"""Check the two L1 paths while the returning app is ahead of its Comet service."""

from pathlib import Path
import unittest
from unittest.mock import patch

import recovery_return as returning


def history(replace):
    # Shape only. The model checks the contents of every column.
    return tuple(returning.Row(replace, step, *([0] * 15)) for step in range(7+replace))


class ReturnTests(unittest.TestCase):
    def test_two_complete_paths(self):
        keep, sibling = history(0), history(1)
        self.assertEqual(set(returning.index([keep, sibling])), {(0,), (1,)})
        for bad in ([], [keep], [sibling], [keep, keep, sibling], [keep, history(2)],
                    [keep, sibling[:-1]], [keep[::-1], sibling], [keep, sibling[1:]],
                    [keep, sibling[:2] + keep[2:3] + sibling[3:]]):
            with self.subTest(histories=bad), self.assertRaises(SystemExit):
                returning.index(bad)

    def test_every_observation_has_controls(self):
        logs = returning.index(map(history, (0, 1)))
        self.assertEqual(len(returning.Row._fields), 17)
        changes = list(returning.controls(logs))
        self.assertEqual(len(changes), 255)
        self.assertEqual(len(set(changes)), 255)
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], changes)
                for field in row._fields[1:]:
                    variant = row._replace(**{field: getattr(row, field) ^ 1})
                    self.assertIn(rows[:i] + (variant,) + rows[i+1:], changes)

    def test_only_the_branch_choice_crosses_directions(self):
        for replace in (0, 1):
            for driven in (True, False):
                actor = 1 + (replace ^ driven)
                output = f"ETNA-ROLES {actor} {3-actor}\n"
                rows = history(replace)
                with patch.object(returning, "run_case", return_value=output) as run, \
                        patch.object(returning, "parse", return_value=[rows]):
                    result = returning.observe(Path("."), None, {}, replace, driven=driven)
                    self.assertEqual(result, rows)
                    name, variable, inputs = run.call_args.args[-3:]
                    self.assertEqual(variable, "ETNA_JOINT_INPUTS")
                    self.assertEqual(name, "returned::driven" if driven else returning.NATIVE[replace])
                    self.assertEqual(inputs, [replace] if driven else None)

    def test_reject_the_wrong_branch_or_voter_assignment(self):
        for output, observed in (("", [history(0)]), ("ETNA-ROLES 1 2", [history(0)]),
                                 ("ETNA-ROLES 2 1", [history(1)]),
                                 ("ETNA-ROLES 2 1", [history(0), history(1)]),
                                 ("ETNA-ROLES 2 1\nETNA-ROLES 2 1", [history(0)])):
            with patch.object(returning, "run_case", return_value=output), \
                    patch.object(returning, "parse", return_value=observed), \
                    self.assertRaises(SystemExit):
                returning.observe(Path("."), None, {}, 0, driven=True)
