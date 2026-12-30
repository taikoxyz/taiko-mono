"""Protect the distinction between a selected recovery and a finalized genesis."""

import unittest

import recovery_reorg as rr


class RecoverySwitch(unittest.TestCase):
    def setUp(self):
        self.key = (2, 2, 5)
        # The orphaned branch recovered immediately. The replacement
        # invalidates the nonce, rejects the old call, then recovers.
        self.rows = (
            rr.Row(*self.key, 1, 2, 1, 1, 1, 1, 0, 2, 0, 0, 1, 0, 0, 1, 0, 2, 1, 2),
            rr.Row(*self.key, 2, 2, 1, 2, 3, 1, 0, 2, 0, 0, 1, 0, 0, 1, 0, 2, 1, 2),
            rr.Row(*self.key, 3, 2, 1, 2, 3, 1, 1, 2, 0, 1, 1, 0, 0, 1, 1, 2, 1, 0),
            rr.Row(*self.key, 4, 2, 1, 2, 3, 1, 2, 2, 0, 1, 1, 0, 0, 1, 2, 2, 1, 0),
            rr.Row(*self.key, 5, 2, 1, 2, 3, 1, 3, 2, 1, 2, 1, 2, 3, 1, 1, 1, 1, 0),
        )

    def test_inputs(self):
        self.assertEqual((len(rr.GRID), len(rr.DRIVEN), len(rr.NATIVE)), (84, 42, 42))
        self.assertEqual(rr.NATIVE ^ rr.DRIVEN, rr.GRID)
        for b in range(14):
            self.assertEqual({a for _, a, k in rr.GRID if k == b}, {0, 2, 9})

    def test_finalization_must_cover_each_header_once(self):
        self.assertEqual(rr.index([self.rows], {self.key}), {self.key: self.rows})
        for rows in (self.rows[1:], self.rows[::-1], self.rows + self.rows[-1:],
                     self.rows[:2] + self.rows[3:], self.rows[:3] + self.rows[2:4],
                     self.rows[:-1] + (self.rows[-1]._replace(depth=2),)):
            with self.assertRaises(SystemExit):
                rr.index([rows], {self.key})

    def test_negative_cases_include_reverted_execution_and_genesis(self):
        bad = list(rr.controls({self.key: self.rows}))
        self.assertEqual(len(set(bad)), len(bad))
        self.assertNotIn(self.rows, bad)
        for i, field in [(3, "receipt"), (3, "auth"), (2, "generation"),
                         (4, "recovery"), (4, "initial"), (0, "runner"), (1, "work"), (4, "lookup")]:
            row = self.rows[i]
            self.assertTrue(any(len(x) == 5 and x[i] != row and
                                x[i]._replace(**{field: getattr(row, field)}) == row
                                for x in bad))
        self.assertIn(self.rows[:-2] + self.rows[-1:], bad)

    def test_genesis_clock(self):
        logs = {self.key: self.rows}
        baseline = [f'ETNA-TIME [2,2,5,{i},60,"1970-01-01T00:01:00Z"]' for i in range(1, 6)]
        rr.check_times(baseline, logs)
        for bad in (baseline[:4], baseline + baseline[-1:],
                    baseline[:4] + [baseline[-1].replace("5,60", "5,61")],
                    [s.replace("T00:", "T01:") for s in baseline],
                    [s.replace("00Z", "00.1Z") for s in baseline],
                    [s.replace("00Z", "00.0000001Z") for s in baseline],
                    [s.replace("T00:", " 00:") for s in baseline],
                    [s.replace("Z", "") for s in baseline]):
            with self.assertRaises(SystemExit):
                rr.check_times(bad, logs)
