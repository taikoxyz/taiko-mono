"""Check that loop alignment preserves independently selected retries."""

import unittest
from pathlib import Path
from unittest.mock import patch

import runner_loop as loop


class LoopTests(unittest.TestCase):
    # After two deadline retries, a rival lands half the current job during
    # the third backoff. The next invocation still proves the full batch.
    rows = tuple(loop.Row(1, 9, *values) for values in (
        (1, 0, 0, 0, 6, 6, 1, 1, 6, 0),
        (2, 10, 6, 6, 12, 6, 1, 0, 6, 5),
        (3, 25, 6, 6, 12, 0, 1, 0, 6, 5),
        (4, 50, 6, 6, 12, 0, 1, 0, 6, 5),
        (5, 85, 9, 6, 12, 0, 1, 1, 12, 0),
        (6, 95, 12, 12, 18, 6, 1, 1, 18, 0),
        (7, 105, 18, 0, 0, 0, 0, 0, 18, 0),
    ))

    def test_only_mode_and_rival_cross_to_the_real_loop(self):
        self.assertEqual(loop.DRIVEN | loop.NATIVE, {(m, r) for m in range(3) for r in (0, 9, 12)})
        self.assertTrue(loop.DRIVEN.isdisjoint(loop.NATIVE))
        model = {(1, 9): self.rows}
        with patch("runner_loop.lander") as run, patch("runner_loop.parse", return_value=[self.rows]):
            with patch("runner_loop.DRIVEN", {(1, 9)}):
                for rows in (self.rows, self.rows[:1]):
                    loop.observe(Path("sample"), {(1, 9): rows})
                    self.assertEqual(run.call_args.args[-1], [(1, 9)])
            with patch("runner_loop.NATIVE", {(1, 9)}):
                self.assertEqual(loop.observe(Path("sample")), model)
                self.assertIsNone(run.call_args.args[-1])

    def test_incomplete_reordered_and_mixed_polls_fail(self):
        rows = self.rows
        for histories in ([], [rows, rows], [rows[:-1]], [rows[:1] + rows[2:]],
                          [rows[::-1]], [rows[:-1] + (rows[-1]._replace(rival=12),)]):
            with self.subTest(histories=histories), self.assertRaises(SystemExit):
                loop.index(histories, {(1, 9)})

    def test_late_retry_and_suffix_rebuild_controls(self):
        rows = self.rows
        altered = set(loop.controls({(1, 9): rows}))
        self.assertNotIn(rows, altered)
        self.assertIn(rows[:4] + (rows[4]._replace(p=9, reads=3),) + rows[5:], altered)
        self.assertIn(rows[:4] + tuple(r._replace(now=r.now+10) for r in rows[4:]), altered)
        self.assertIn(rows[:1] + (rows[1]._replace(pending=0),) + rows[2:], altered)
        self.assertIn(rows[:-1], altered)
