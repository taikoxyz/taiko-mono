"""A replacement changes the identities of the two signers without changing the quorum size."""

import json
from pathlib import Path
import unittest
from unittest.mock import patch

import recovery_roster as roster


def history(depth):
    count = 7 + int(depth != 0)

    def sample(k):
        # Only the last four rows advance the tip and include a prior commit.
        tip = 8 + max(0, k - (count - 5))
        added, removed = {0: (12, 3), 1: (4, 2)}.get(depth, (0, 0))
        return roster.Row(depth, k, 2, 0, 0, 0, 3, 3, tip - 4, tip, 3, 3, 3, 3, 3,
                          3 if tip > 8 else 0,
                          added if tip == 9 else 0, removed if tip == 9 else 0)

    return tuple(sample(k) for k in range(count))


def output(depth, roles):
    return (f"ETNA-WORKSPACE {Path('crates/lander').resolve()}\n"
            f"ETNA-ROSTER {roles}\nETNA {json.dumps(history(depth))}\n"
            "test result: ok. 1 passed; 0 failed; 0 ignored;\n")


class RosterTest(unittest.TestCase):
    def test_every_depth_is_required_in_both_directions(self):
        a, b, c = map(history, range(3))
        logs = roster.index([c, b, a])
        self.assertEqual(set(logs), {(0,), (1,), (2,)})
        self.assertEqual(len(set(roster.controls(logs))), 1295)
        for bad in ((a, b), (a, a, c), (a, b[:-1], c), (a, b, c[::-1]),
                    (a, b, b[:1]+c[1:]), (a, b, history(3))):
            with self.assertRaises(SystemExit):
                roster.index(bad)

    def test_change_one_member_without_changing_the_count(self):
        logs = roster.index(map(history, range(3)))
        x = logs[0,]
        target = x[-1]._replace(signing=12, voters=12, prior=12)
        logs[0,] = x[:-1] + (target,)
        controls = set(roster.controls(logs))
        for field in ("signing", "voters", "prior"):
            for pair in (3, 5, 6, 9, 10):
                self.assertIn(x[:-1] + (target._replace(**{field: pair}),), controls)

    def test_check_the_update_even_when_the_number_of_changes_is_right(self):
        logs = roster.index(map(history, range(3)))
        rows = logs[1,]
        i = next(i for i, row in enumerate(rows) if row.tip == 9)
        controls = set(roster.controls(logs))
        for bad in (rows[i]._replace(added=1), rows[i]._replace(removed=8)):
            self.assertIn(rows[:i] + (bad,) + rows[i+1:], controls)
        # At the next height the update list should be empty again.
        self.assertIn(rows[:i+1] + (rows[i+1]._replace(added=1),) + rows[i+2:], controls)

    @patch.object(roster, "run_case")
    def test_forward_sends_only_the_depth_and_moves_the_keys(self, run):
        for depth in range(3):
            for driven, roles in ((False, "0 1 2 3"), (True, "3 2 1 0")):
                run.return_value = output(depth, roles)
                rows = roster.observe(Path("."), "bin", {}, depth, driven=driven)
                self.assertEqual(rows, history(depth))
                name = "views::roster::driven" if driven else roster.NATIVE[depth]
                self.assertEqual(run.call_args.args[3:],
                                 (name, "ETNA_JOINT_INPUTS", [depth] if driven else None))

    @patch.object(roster, "run_case")
    def test_reject_permutation_that_keeps_ac_on_the_same_peers(self, run):
        run.return_value = output(1, "2 3 0 1")
        with self.assertRaises(SystemExit):
            roster.observe(Path("."), "bin", {}, 1, driven=True)

    @patch.object(roster, "run_case")
    def test_reject_mixed_depth_wrong_role_and_extra_marker(self, run):
        for text in (output(0, "0 1 2 3"), output(1, "3 2 1 0"),
                     output(1, "0 1 2 3") + "ETNA-ROSTER 0 1 2 3\n"):
            run.return_value = text
            with self.assertRaises(SystemExit):
                roster.observe(Path("."), "bin", {}, 1)
