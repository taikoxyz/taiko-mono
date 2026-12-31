"""Regression checks for the joint G1 restart comparison."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import recovery_joint as joint


# The second network changes one EL by one block.
PLANS = {4: [(0, 4, 0), (1, 0, 1), (2, 1, 4), (4, 3, 0)],
         5: [(0, 4, 0), (1, 0, 1), (2, 1, 5), (4, 3, 0)]}


def samples():
    # The local runner checks the shape. TLC checks individual output values.
    return [tuple(joint.Row(lag, *key, step, 1, 2, 6, 2, 31, 0, 6, 6, 2, 31, 0, 0, 6, 2, 5)
                  for step in range(14)) for lag in PLANS for key in PLANS[lag]]


class JointTests(unittest.TestCase):
    def test_schedule_contains_only_the_three_losses(self):
        logs = joint.index(reversed(samples()))
        self.assertEqual(len(joint.Row._fields), 20)
        self.assertEqual(joint.Row._fields[:4], ("max_lag", "loss6", "loss7", "el8"))
        altered = [tuple(row._replace(safe=0, info=1, waited=8, confirmed=1) for row in rows)
                   for rows in samples()]
        for lag in PLANS:
            self.assertEqual(joint.inputs(logs, lag), PLANS[lag])
            self.assertEqual(joint.inputs(joint.index(altered), lag), PLANS[lag])

    def test_no_mixed_networks_or_missing_boundary_case(self):
        rows = samples()
        self.assertEqual(len(joint.index(rows[:4], 4)), 4)
        self.assertEqual(len(joint.index(rows[4:], 5)), 4)
        for mixed, lag in [(rows[:4], 5), (rows[4:], 4), (rows, 4),
                           ([*rows[:3], rows[7]], 4), (rows[:4], None), (rows[4:], None)]:
            with self.subTest(lag=lag), self.assertRaises(SystemExit):
                joint.index(mixed, lag)

    def test_no_partial_or_spliced_restart(self):
        rows, *others = samples()
        malformed = [rows[1:], rows[::-1], rows + rows[-1:],
                     (*rows[:4], *others[1][4:]),
                     tuple(r._replace(loss7=2) for r in rows),
                     tuple(r._replace(el8=1) for r in rows)]
        for i in range(14):
            malformed.append(rows[:i] + tuple(r._replace(step=r.step - 1) for r in rows[i+1:]))
        for group in (others, [rows, rows, *others], *([broken, *others] for broken in malformed)):
            with self.subTest(lengths=list(map(len, group))), self.assertRaises(SystemExit):
                joint.index(group)

    def test_omissions_and_each_distinct_output_have_a_control(self):
        logs = joint.index(samples())
        bad = list(joint.controls(logs))
        self.assertEqual(len(bad), 8 * 14 * 17)
        self.assertEqual(len(set(bad)), len(bad))
        self.assertTrue(set(bad).isdisjoint(logs.values()))
        rows = logs[5, 2, 1, 5]
        self.assertIn(rows[:6] + rows[7:], bad)
        for step in (9, 10, 11, 13):
            self.assertIn(rows[:step] + rows[step+1:], bad)
        for field in ("step", "disk", "anchor", "files", "restarted", "latest", "safe",
                      "finalized", "held", "waited", "info", "comet", "trusted", "confirmed"):
            changed = rows[2]._replace(**{field: getattr(rows[2], field) ^ 1})
            self.assertIn(rows[:2] + (changed,) + rows[3:], bad)

    def test_install_does_not_replace_existing_client_files(self):
        with TemporaryDirectory() as temp:
            client = Path(temp)
            src = client / "crates/test-harness/src"
            tests = client / "crates/lander/tests"
            src.mkdir(parents=True)
            (tests / "support").mkdir(parents=True)
            original = src / "consensus.rs"
            original.write_text("// test harness\n")
            occupied = tests / "formal_joint.rs"
            occupied.write_text("existing test")
            with self.assertRaises(SystemExit):
                joint.install(client)
            self.assertEqual(original.read_text(), "// test harness\n")
            self.assertEqual(occupied.read_text(), "existing test")
            occupied.unlink()
            joint.install(client)
            staged = {p: p.read_bytes() for p in client.rglob("*.rs")}
            self.assertIn(occupied, staged)
            self.assertTrue(staged[original].startswith(b"// test harness\n"))
            with self.assertRaises(SystemExit):
                joint.install(client)
            self.assertEqual({p: p.read_bytes() for p in client.rglob("*.rs")}, staged)

    def test_post_restart_voters_are_observed_separately_from_quorum(self):
        # H7, H8 and H9 are the first successors produced after each stop.
        rows = "ETNA-VOTERS 7 14\nETNA-VOTERS 8 15\nETNA-VOTERS 9 7\n"
        self.assertEqual(joint.voters(rows), {7: 14, 8: 15, 9: 7})
        for bad in (rows.splitlines()[0], rows + rows, rows.replace("7 14", "7 3"),
                    rows.replace("8 15", "8 31"), rows.replace("8 15", "9 15"),
                    rows.replace("9 7", "10 7"), rows.replace("9 7", "9 n/a")):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                joint.voters(bad)

    def test_fresh_networks_must_assign_the_plans_to_different_peers(self):
        stdout = "ETNA-VOTERS 7 13\nETNA-VOTERS 8 11\nETNA-VOTERS 9 14\n"
        histories = samples()[4:]
        with patch.object(joint, "run_case", return_value=stdout), \
                patch.object(joint, "parse", return_value=histories):
            with self.assertRaisesRegex(SystemExit, "assignment"):
                joint.observe(Path("."), None, {}, 5)
            histories.reverse()
            with self.assertRaisesRegex(SystemExit, "assignment"):
                joint.observe(Path("."), None, {}, 5, joint.index(samples()))
