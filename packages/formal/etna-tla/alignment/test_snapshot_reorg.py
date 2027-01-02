"""The history reader keeps branch identity separate from the checkpoint value."""

import unittest

import snapshot_reorg as snap


class SnapshotHistories(unittest.TestCase):
    def setUp(self):
        self.key = (2, 2, 1, 1, 3, 1, 1)
        self.rows = (snap.Row(*self.key, 1, 7, 1, 3, 2, 1, 2),
                     snap.Row(*self.key, 2, 7, 3, 2, 4, 1, 4))

    def test_grid(self):
        self.assertEqual((len(snap.GRID), len(snap.NATIVE), len(snap.DRIVEN)), (144, 72, 72))
        self.assertEqual(snap.NATIVE ^ snap.DRIVEN, snap.GRID)
        self.assertIn(self.key, snap.GRID)
        self.assertNotIn((2, 2, 3, 1, 1, 1, 1), snap.GRID)
        for split in range(8):
            self.assertEqual(sum(k[-1] == split for k in snap.GRID), 18)

    def test_pair_required(self):
        self.assertEqual(snap.index([self.rows], {self.key}), {self.key: self.rows})
        for rows in (self.rows[:1], self.rows[::-1], self.rows * 2,
                     (self.rows[0], self.rows[1]._replace(split=0))):
            with self.assertRaises(SystemExit):
                snap.index([rows], {self.key})

    def test_runner_observations_are_required(self):
        cold = (2, 2, 1, 1, 3, 1, 0)
        both = {cold, self.key}
        before = "ETNA-SCAN 2 0 0 Waiting"
        between = "ETNA-SCAN 2 1 1 Rebuild"
        snap.check_runner([before, between], both)
        for bad in ([before], [before, before, between], [before, "ETNA-SCAN 2 1 0 Waiting"]):
            with self.assertRaises(SystemExit):
                snap.check_runner(bad, both)

    def test_altered_history_keeps_inputs(self):
        changed = list(snap.controls({self.key: self.rows}))
        self.assertEqual(len(changed), len(set(changed)))
        self.assertNotIn(self.rows, changed)
        self.assertIn(self.rows[:1], changed)
        self.assertTrue(all(rows[0][:7] == self.key for rows in changed))
        for field in ("number", "pin", "seen", "result", "tip"):
            self.assertTrue(any(getattr(rows[0], field) != getattr(self.rows[0], field)
                                for rows in changed if len(rows) == 2))
