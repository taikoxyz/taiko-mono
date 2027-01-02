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
        new = {0: 12, 1: 5}.get(depth, 3)
        selected = new if tip >= 9 else 3
        signing = new if tip >= 11 else 3
        return roster.Row(depth, k, 2, 0, 0, 0, 3, 3, tip - 4, tip, selected, signing,
                          new if tip >= 10 else 3, selected, signing,
                          new if tip == 12 else 3 if tip > 8 else 0,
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
        target = x[-1]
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

    def test_both_comparison_directions_use_paired_networks(self):
        histories = [history(d) for d in range(3)]
        with (patch.object(roster, "options", return_value=("jar", "rev", False)),
              patch.object(roster, "tlc", return_value=histories),
              patch.object(roster.joint, "network") as network,
              patch.object(roster, "paired", side_effect=histories * 2) as paired,
              patch.object(roster, "compare") as compare):
            network.return_value.__enter__.return_value = (Path("."), "binary", {})
            roster.main()
        self.assertCountEqual([(c.args[3], c.kwargs.get("driven", False))
                               for c in paired.call_args_list],
                              [(d, driven) for d in range(3) for driven in (False, True)])
        compare.assert_called_once()
        for rows in compare.call_args.args[4:7]:
            self.assertEqual(rows, roster.index(histories))

    @patch.object(roster, "run_case")
    def test_pair_each_schedule_with_two_reopens_of_c(self, run):
        for depth, case in enumerate(("keep", "replace_one", "replace_two")):
            for driven, roles, peer in ((False, "0 1 2 3", 2), (True, "3 2 1 0", 1)):
                run.reset_mock()
                clean = output(depth, roles)
                selected = (12, 5, 3)[depth]
                markers = (f"ETNA-SYNC {peer} 9 true false\n"
                           f"ETNA-REOPEN {peer} 9 9 5 3 3 {selected} 1\n"
                           f"ETNA-SYNC {peer} 10 false false\n"
                           f"ETNA-REOPEN {peer} 10 10 6 3 {selected} {selected} 1\n")
                run.side_effect = [clean, markers + clean]
                rows = roster.paired(Path("."), "bin", {}, depth, driven=driven)
                self.assertEqual(rows, history(depth))
                name = "driven" if driven else case
                self.assertEqual([c.args[3:] for c in run.call_args_list],
                                 [(f"views::roster::{prefix}{name}", "ETNA_JOINT_INPUTS",
                                   [depth] if driven else None) for prefix in ("", "reopen_")])

    @patch.object(roster, "run_case")
    def test_require_both_reopens_in_order_only_on_the_second_network(self, run):
        clean = output(1, "0 1 2 3")
        first = "ETNA-SYNC 2 9 true false\nETNA-REOPEN 2 9 9 5 3 3 5 1\n"
        last = "ETNA-SYNC 2 10 false false\nETNA-REOPEN 2 10 10 6 3 5 5 1\n"
        with self.assertRaises(SystemExit):
            run.return_value = first + last + clean
            roster.observe(Path("."), "bin", {}, 1)
        for markers in ("", first, last, last + first, first + last + last,
                        first.replace("true false", "true true") + last,
                        first + last.replace("false false", "unknown false"),
                        first + last.split("\n", 1)[1]):
            with self.assertRaises(SystemExit):
                run.return_value = markers + clean
                roster.observe(Path("."), "bin", {}, 1, reopen=True)
        for i, line in enumerate((first, last)):
            sync, report = line.split("\n", 1)
            for field in range(1, 9):
                parts = report.split()
                parts[field] = str(int(parts[field]) + 1)
                markers = [first, last]
                markers[i] = sync + "\n" + " ".join(parts) + "\n"
                run.return_value = "".join(markers) + clean
                with self.subTest(row=i, field=field), self.assertRaises(SystemExit):
                    roster.observe(Path("."), "bin", {}, 1, reopen=True)

    @patch.object(roster, "observe")
    def test_compare_successor_commit_even_after_the_last_reopen(self, observe):
        clean = history(1)
        observe.side_effect = [clean, clean[:-1] + (clean[-1]._replace(prior=12),)]
        with self.assertRaisesRegex(SystemExit, "depth 1"):
            roster.paired(Path("."), "bin", {}, 1)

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
