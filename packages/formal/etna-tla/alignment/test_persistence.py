"""Keep first-block and later restarts distinguishable at each durable boundary."""

import unittest

import sensitivity


class PersistenceTest(unittest.TestCase):
    def test_exports_cover_every_interruption_and_both_controls(self):
        self.assertIn("PersistenceTrace", sensitivity.BASELINES)
        import persistence as disk

        self.assertEqual(disk.DRIVEN, {
            (initial, target, cut)
            for initial, target in [(1, 1), (7, 7), (7, 8)] for cut in range(1, 6)
        })
        self.assertEqual(disk.NATIVE - disk.DRIVEN, {
            (initial, target, cut)
            for initial, target in [(2, 2), (1001, 1001), (1001, 1002)] for cut in range(1, 6)
        })
        self.assertLess(disk.DRIVEN, disk.NATIVE)

    def setUp(self):
        # First block after checkpoint 6. The app has committed 7 but
        # consensus has not saved its state. A second open changes nothing.
        self.rows = [
            (1, 0, 0, 0, 0, 0, 0, 0, 0, 0),
            (2, 0, 7, 0, 0, 0, 0, 0, 0, 0),
            (3, 0, 7, 0, 1, 0, 0, 0, 0, 0),
            (4, 7, 7, 0, 1, 0, 0, 0, 0, 0),
            (6, 7, 7, 0, 1, 0, 0, 0, 0, 0),
            (7, 7, 7, 0, 1, 2, 0, 0, 0, 0),
            (8, 7, 7, 0, 1, 2, 0, 0, 0, 0),
        ]

    def test_omit_reorder_or_relabel_event(self):
        from persistence import Row, index

        key = (7, 7, 4)
        rows = tuple(Row(*key, *row) for row in self.rows)
        self.assertEqual(index([rows], {key}), {key: rows})
        for logs in ([], [()], [rows, rows], [rows[:-1]], [rows[:3] + rows[4:]],
                     [rows[:3] + rows[4:5] + rows[3:4] + rows[5:]],
                     [rows[:2] + (rows[2]._replace(cut=3),) + rows[3:]]):
            with self.subTest(logs=logs), self.assertRaises(SystemExit):
                index(logs, {key})
        with self.assertRaises(SystemExit):
            index([rows], {(7, 8, 4)})

    def test_detect_each_bad_store_even_if_later_repaired(self):
        from persistence import Row, controls

        key = (7, 7, 4)
        rows = tuple(Row(*key, *row) for row in self.rows)
        bad = list(controls({key: rows}))
        self.assertEqual(len(set(bad)), len(bad))
        self.assertNotIn(rows, bad)
        for i, row in enumerate(rows):
            self.assertIn(rows[:i] + rows[i+1:], bad)
            for name in Row._fields[4:]:
                change = row._replace(**{name: getattr(row, name) ^ 1})
                self.assertIn((*rows[:i], change, *rows[i+1:]), bad)
        # This is a structurally valid, but false, claim of recovery.
        repaired = rows[-2]._replace(state=7, result=1, replayed=1)
        self.assertIn((*rows[:-2], repaired, repaired._replace(event=8, replayed=0)), bad)

    def test_strict_recovery_distinguishes_both_attempts(self):
        from persistence import Row, incomplete

        key = (7, 7, 4)
        rows = tuple(Row(*key, *row) for row in self.rows)
        self.assertEqual(incomplete({key: rows}), {key})
        first = rows[-2]._replace(state=7, result=1, replayed=1)
        again = first._replace(event=8, replayed=0)
        for tail in [(first, rows[-1]), (rows[-2], again), (first, again._replace(state=0))]:
            self.assertEqual(incomplete({key: (*rows[:-2], *tail)}), {key})
        self.assertEqual(incomplete({key: (*rows[:-2], first, again)}), set())

    def test_idle_empty_store_can_finish_at_zero(self):
        from persistence import Row, incomplete

        key = (7, 7, 1)
        start = Row(*key, *self.rows[0])
        log = (start, start._replace(event=6), start._replace(event=7, result=1, init=1),
               start._replace(event=8, result=1, init=1))
        self.assertEqual(incomplete({key: log}), set())

    def test_first_block_replay_rejects_stock_interruption(self):
        from persistence import Row, controls

        for cut in (2, 3, 4):
            key = (7, 7, cut)
            prefix = tuple(Row(*key, *row) for row in self.rows[:cut])
            live = int(cut != 4)
            before = prefix[-1]._replace(event=6)
            success = Row(*key, 7, 7, 7, 7, 1, 1, 1, live, live, live)
            again = success._replace(event=8, replayed=0, finalized=0, commits=0, init=0)
            failed = before._replace(event=7, result=2, init=live)
            stock = (*prefix, before, failed, failed._replace(event=8))
            replay = (*prefix, before, success, again)
            self.assertIn(stock, controls({key: replay}))
            self.assertIn(replay, controls({key: stock}))

    def test_unrecognized_replay_change_never_builds(self):
        from pathlib import Path
        from tempfile import TemporaryDirectory
        from unittest.mock import patch
        from persistence import reviewed_patch

        with TemporaryDirectory() as root, patch("subprocess.run") as command:
            source = Path(root) / "unrecognized.diff"
            for content in (b"", b"@@ -1 +1 @@\n-a\n+b\n"):
                source.write_bytes(content)
                with self.assertRaisesRegex(SystemExit, "Unrecognized"):
                    reviewed_patch(source)
            command.assert_not_called()

    def test_strict_model_check_accepts_only_a_complete_run_or_a_terminal_witness(self):
        from pathlib import Path
        from unittest.mock import patch
        import persistence as disk

        ok = ("Finished checking temporal properties in 00s\n"
              "Model checking completed. No error has been found.\n")
        failure = ("Error: Temporal properties were violated.\n"
                   "Error: The following behavior constitutes a counter-example:\n")
        goal = 'stage |-> "blocked"'
        counterexample = (failure + "State 2: <Next>\n" + goal + "\nState 3: Stuttering\n"
                          "Finished checking temporal properties in 00s\n")
        with patch("persistence.subprocess.run") as run:
            def check(code, text):
                run.return_value.returncode = code
                run.return_value.stdout = text
                return disk.recovery_goal(Path("tools.jar"), "Promotion", "PromotionTrace",
                                          goal)
            self.assertTrue(check(0, ok))
            self.assertFalse(check(13, counterexample))
            for code, text in [(0, ok.splitlines()[1]), (12, counterexample),
                               (13, failure), (13, counterexample.replace(goal, "")),
                               (13, counterexample.replace("Stuttering", "not terminal")),
                               (13, "State 1: " + goal + "\n" + failure + "State 2: <Next>\nState 3: Stuttering")]:
                with self.assertRaises(SystemExit):
                    check(code, text)
