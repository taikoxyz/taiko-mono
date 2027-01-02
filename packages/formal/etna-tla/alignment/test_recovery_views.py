"""Check role permutations, coverage of both delays and the reverse replay controls."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import recovery_views as views


PLANS = [(a, b, c) for a in (1, 2) for b in (0, 1) for c in (0, 1)]


def history(laggers, staged, interrupt=0):
    # Only the shape is known to the driver. TLC checks the actual observations.
    return tuple(views.Row(laggers, staged, interrupt, i, *([0]*16))
                 for i in range(5 + laggers + staged + 2*interrupt))


class ViewTests(unittest.TestCase):
    def test_distinct_delays_and_release_paths(self):
        trials = [history(*p) for p in PLANS]
        self.assertEqual(set(views.index(reversed(trials))), set(PLANS))
        for wrong in ((), trials[0], trials[-1][:-1], trials[-1][::-1], history(3, 0),
                      history(2, 2), history(2, 1, 2), trials[0][:1] + trials[-1][1:]):
            with self.subTest(wrong=wrong), self.assertRaises(SystemExit):
                views.index([*trials[:-1], wrong])

    def test_each_boundary_and_output(self):
        logs = views.index(history(*p) for p in PLANS)
        controls = list(views.controls(logs))
        self.assertEqual(len(controls), 1152)
        self.assertEqual(len(set(controls)), 1152)
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], controls)
                for field in row._fields[3:]:
                    wrong = row._replace(**{field: getattr(row, field) ^ 1})
                    self.assertIn(rows[:i] + (wrong,) + rows[i+1:], controls)

    def test_forward_supplies_only_the_three_choices_and_swaps_peers(self):
        for plan in PLANS:
            rows = history(*plan)
            for driven in (False, True):
                actor = 3-plan[0] if driven else plan[0]
                output = f"ETNA-ROLES {actor} {3-actor}\n"
                with patch.object(views, "run_case", return_value=output) as run, \
                        patch.object(views, "ballots", return_value={}) as evidence, \
                        patch.object(views, "parse", return_value=[rows]):
                    self.assertEqual(views.observe(Path("."), None, {}, plan, driven=driven), rows)
                    evidence.assert_called_once_with(output, actor, plan[0])
                    name, variable, inputs = run.call_args.args[-3:]
                    self.assertEqual(name, "views::driven" if driven else views.NATIVE[plan])
                    self.assertEqual(variable, "ETNA_JOINT_INPUTS")
                    self.assertEqual(inputs, list(plan) if driven else None)

    def test_one_bound_history_and_expected_assignment(self):
        rows = history(1, 0)
        ok = "ETNA-ROLES 1 2\n"
        for wrong, logs in [(ok, [rows, rows]), (ok, [history(2, 0)]),
                            (ok, [history(1, 1)]), (ok, [history(1, 0, 1)]), (ok, []), (ok, [()]),
                            (ok.replace("1 2", "2 1"), [rows]),
                            (ok + ok, [rows])]:
            with self.subTest(wrong=wrong), \
                    patch.object(views, "run_case", return_value=wrong), \
                    patch.object(views, "parse", return_value=logs), \
                    patch.object(views, "ballots"), self.assertRaises(SystemExit):
                views.observe(Path("."), None, {}, (1, 0, 0))

    def test_fixture_install_does_not_replace_existing_sources(self):
        with TemporaryDirectory() as temp:
            client = Path(temp)
            for path in ("test-harness/src/lib.rs", "lander/tests/formal_joint.rs"):
                file = client / "crates" / path
                file.parent.mkdir(parents=True)
                file.write_text("// source\n")
            (file.parent / "support").mkdir()
            views.install(client)
            before = {p: p.read_bytes() for p in client.rglob("*.rs")}
            self.assertEqual(len(before), 2 + len(views.FIXTURES))
            for source, target in views.FIXTURES.items():
                self.assertEqual(before[client / "crates" / target], (views.HERE / source).read_bytes())
            with self.assertRaises(SystemExit):
                views.install(client)
            self.assertEqual({p: p.read_bytes() for p in before}, before)
