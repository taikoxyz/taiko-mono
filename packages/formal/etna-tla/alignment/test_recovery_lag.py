"""A lagging reader can reach either the stored generation or its successor."""

import unittest
from unittest.mock import patch

import recovery_lag as lag
import recovery_reorg as fork
from check import changed


class LaggingFinality(unittest.TestCase):
    def setUp(self):
        self.key = (2, 9, 12, 2, 1, 3)
        # B2 recovers. A second recovery at B3 supersedes the store.
        self.rows = (
            lag.Row(*self.key, 1, 1, 2, 1, 0, 0, 0, 0, 0, 0),
            lag.Row(*self.key, 2, 1, 2, 1, 0, 0, 0, 0, 0, 0),
            lag.Row(*self.key, 3, 1, 2, 3, 2, 3, 0, 2, 3, 0),
        )
        self.base = tuple(fork.Row(*self.key[:3], i, 2, 2, 2, 3, 3, d, 2, g, g, v, 2 if g else 0,
                                   d if g else 0, v, int(d > 0), 1, 1, 0)
                          for i, (d, g, v) in enumerate(((0, 0, 1), (0, 0, 1), (1, 0, 2),
                                                        (2, 1, 3), (3, 2, 3)), 1))

    def test_both_directions_cover_every_ordering(self):
        self.assertEqual((len(lag.GRID), len(lag.NATIVE), len(lag.DRIVEN)), (48, 24, 24))
        self.assertEqual(lag.GRID, lag.NATIVE ^ lag.DRIVEN)
        for group in (lag.NATIVE, lag.DRIVEN):
            self.assertEqual({k[1:] for k in group}, {k[1:] for k in lag.GRID})
            self.assertEqual({k[0] for k in group}, {0, 2})
            self.assertTrue(all(k[:3] in fork.GRID and k[4] < k[3] <= k[5] for k in group))

    def test_retry_must_be_observed_in_order_before_release(self):
        r = self.rows
        self.assertEqual(lag.index([r], {self.key})[self.key], r)
        for bad in ([r, r], [r[1:]], [r[::-1]], [r + r[-1:]], [changed(r, 1, event=1)],
                    [changed(r, 2, release=2)]):
            with self.assertRaises(SystemExit):
                lag.index(bad, {self.key})

    def test_link_installed_and_observed_generations_to_the_original_fork(self):
        parent = {self.key[:3]: self.base}
        lag.match_finality(parent, {self.key: self.rows})
        for i in range(3):
            for field in ("stored", "cut", "depth", "generation"):
                with self.assertRaises(SystemExit):
                    lag.match_finality(parent, {self.key: changed(self.rows, i, **{field: 7})})
        for bad in ({}, {self.key[:3]: self.base[1:]},
                    {self.key[:3]: changed(self.base, 3, recovery=1)}):
            with self.assertRaises(SystemExit):
                lag.match_finality(bad, {self.key: self.rows})

    def test_negative_controls_change_every_field_and_drop_each_read(self):
        bad = set(lag.controls({self.key: self.rows}))
        self.assertEqual(len(bad), 30)
        self.assertNotIn(self.rows, bad)
        for i, row in enumerate(self.rows):
            self.assertIn(self.rows[:i] + self.rows[i+1:], bad)
            for field in lag.Row._fields[7:]:
                self.assertTrue(any(len(t) == 3 and t[i] != row and
                                    changed(t, i, **{field: getattr(row, field)}) == self.rows
                                    for t in bad))

    def test_only_driven_test_receives_schedules(self):
        model = {k: tuple(lag.Row(*k, *r[6:]) for r in self.rows) for k in lag.GRID}
        for group, source in ((lag.NATIVE, None), (lag.DRIVEN, model)):
            with patch.object(lag, "run_node", return_value=[model[k] for k in group]) as run:
                lag.observe("stage", traces=False, model=source)
                payload = {} if source is None else {"ETNA_RECOVERY_LAG": sorted(lag.DRIVEN)}
                self.assertEqual(run.call_args.kwargs, payload)
        with self.assertRaises(SystemExit):
            lag.observe("stage", traces=False, model={})
