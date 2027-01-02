"""Check that loop alignment preserves independently selected retries."""

import unittest
from pathlib import Path
from unittest.mock import patch

import runner_loop as loop


class LoopTests(unittest.TestCase):
    # After two deadline retries, a rival lands half the current job during
    # the third backoff. The next invocation still proves the full batch.
    rows = tuple(loop.Row(1, 9, *values) for values in (
        (1, 0, 0, 0, 6, 6, 1, 1, 6, 0, 1),
        (2, 10, 6, 6, 12, 6, 1, 0, 6, 5, 0),
        (3, 25, 6, 6, 12, 0, 1, 0, 6, 5, 0),
        (4, 50, 6, 6, 12, 0, 1, 0, 6, 5, 0),
        (5, 85, 9, 6, 12, 0, 1, 1, 12, 0, 1),
        (6, 95, 12, 12, 18, 6, 1, 1, 18, 0, 1),
        (7, 105, 18, 0, 0, 0, 0, 0, 18, 0, 0),
    ))

    def test_only_mode_and_rival_cross_to_the_real_loop(self):
        cases = {(m, r) for m in range(3) for r in (0, 9, 12)}
        self.assertEqual(loop.DRIVEN | loop.NATIVE, cases | {(3, 0), (3, 12)})
        self.assertIn((3, 0), loop.DRIVEN)
        self.assertIn((3, 12), loop.NATIVE)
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

    def test_refused_estimates_leave_no_receipt_or_new_proof(self):
        rows = tuple(loop.Row(3, 12, *values) for values in (
            (1, 0, 0, 0, 6, 6, 1, 1, 6, 0, 1),
            (2, 10, 6, 6, 12, 6, 1, 1, 6, 0, 0),
            (3, 20, 6, 6, 12, 0, 0, 1, 6, 0, 0),
            (4, 40, 6, 6, 12, 0, 0, 1, 6, 0, 0),
            (5, 70, 12, 0, 0, 0, 0, 0, 12, 0, 0),
            (6, 80, 12, 12, 18, 6, 1, 1, 18, 0, 1),
            (7, 90, 18, 0, 0, 0, 0, 0, 18, 0, 0),
        ))
        logs = loop.index([rows], {(3, 12)})
        probes = list(loop.controls(logs))
        self.assertEqual(len(probes), len(set(probes)))
        self.assertNotIn(rows, probes)
        for i in range(1, 4):
            self.assertIn(loop.changed(rows, i, receipts=1), probes)
        self.assertIn(loop.changed(rows, 2, proofs=1, reads=6), probes)
        self.assertIn(loop.changed(rows, 4, sends=1), probes)

    def test_late_retry_and_suffix_rebuild_controls(self):
        rows = self.rows
        altered = set(loop.controls({(1, 9): rows}))
        self.assertNotIn(rows, altered)
        self.assertIn(rows[:4] + (rows[4]._replace(p=9, reads=3),) + rows[5:], altered)
        self.assertIn(rows[:4] + tuple(r._replace(now=r.now+10) for r in rows[4:]), altered)
        self.assertIn(rows[:1] + (rows[1]._replace(pending=0),) + rows[2:], altered)
        self.assertIn(rows[:-1], altered)
