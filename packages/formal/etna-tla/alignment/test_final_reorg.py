"""Require each finality step, even if both readers return the same L2 cut."""

import unittest

import final_reorg as final


class FinalHistories(unittest.TestCase):
    def setUp(self):
        self.key = (2, 2, 3, 1, 3, 1)
        self.rows = (final.Row(*self.key, 1, 1, 4, 0, 2, 0, 1, 1, 1),
                     final.Row(*self.key, 2, 2, 4, 0, 2, 0, 1, 1, 1),
                     final.Row(*self.key, 3, 2, 4, 1, 2, 0, 3, 1, 1),
                     final.Row(*self.key, 4, 2, 4, 3, 4, 2, 3, 3, 2))

    def test_grid(self):
        self.assertEqual((len(final.GRID), len(final.NATIVE), len(final.DRIVEN)), (20, 10, 10))
        self.assertEqual(final.NATIVE ^ final.DRIVEN, final.GRID)
        self.assertEqual(sum(3 if k[4] == 1 else 4 for k in final.GRID), 72)
        self.assertIn(self.key, final.GRID)
        self.assertFalse(any(k[5] and (not k[3] or k[4] == 1) for k in final.GRID))

    def test_missing_intermediate_header(self):
        self.assertEqual(final.index([self.rows], {self.key}), {self.key: self.rows})
        for rows in (self.rows[:2] + self.rows[3:], self.rows[::-1], self.rows[:3]):
            with self.assertRaises(SystemExit):
                final.index([rows], {self.key})
        short = tuple(r._replace(depth_b=1, late=0) for r in self.rows)
        with self.assertRaises(SystemExit):
            final.index([short], {short[0][:6]})

    def test_altered_history(self):
        traces = set(final.controls({self.key: self.rows}))
        self.assertEqual(len(traces), 36)
        self.assertNotIn(self.rows, traces)
        self.assertIn(self.rows[:2] + self.rows[3:], traces)
        for field in ("old_first", "old_tip", "new_tip"):
            changed = self.rows[2]._replace(**{field: 1 if field == "old_first" else 2})
            self.assertIn((*self.rows[:2], changed, self.rows[3]), traces)

    def test_continuous_confirmation(self):
        rows = (final.AnchorRow(*self.key, 1, 0, 2, 1, 1, 1, 1, 6),
                final.AnchorRow(*self.key, 2, 0, 2, 1, 1, 1, 1, 6),
                final.AnchorRow(*self.key, 3, 1, 2, 3, 1, 1, 1, 2),
                final.AnchorRow(*self.key, 4, 3, 4, 3, 3, 2, 2, 1))
        model = {self.key: self.rows}
        final.check_anchors(model, [rows])
        for patch in ({"reads": 6}, {"old_first": 1}, {"old_tip": 3}, {"own": 2},
                      {"checkpoint": 4}, {"confirmation": 2}, {"final_depth": 3}):
            bad = rows[:2] + (rows[2]._replace(**patch), rows[3])
            with self.subTest(patch=patch), self.assertRaises(SystemExit):
                final.check_anchors(model, [bad])
        with self.assertRaises(SystemExit):
            final.check_anchors(model, [rows[:-1]])
        with self.assertRaises(SystemExit):
            final.check_anchors(model, [rows[:-1] + (rows[-1]._replace(confirmation=1),)])

    def test_short_finality_has_no_intermediate_read(self):
        key = (2, 2, 3, 1, 1, 0)
        views = (final.Row(*key, 1, 1, 4, 0, 2, 0, 1, 1, 1),
                 final.Row(*key, 2, 2, 4, 0, 2, 0, 1, 1, 1),
                 final.Row(*key, 3, 2, 4, 1, 4, 2, 3, 1, 2))
        rows = (final.AnchorRow(*key, 1, 0, 2, 1, 1, 1, 1, 6),
                final.AnchorRow(*key, 2, 0, 2, 1, 1, 1, 1, 6),
                final.AnchorRow(*key, 3, 1, 4, 3, 1, 2, 2, 1))
        final.check_anchors({key: views}, [rows])
        with self.assertRaises(SystemExit):
            final.check_anchors({key: views}, [rows[:2] + (rows[2]._replace(old_tip=2),)])
