"""The three landing sources share a tip but not necessarily a parent or a fee."""

import unittest
from pathlib import Path
from unittest.mock import patch

import three_landers as race


def history(key):
    """Shape-only data. The projection, not this fixture, determines verdicts."""
    order = [1, 2, 3, 4, 5, 7, 8, 9]
    if key[1::2] == (4, 2):
        order.insert(5, 6)
    if key[-1] == 3:
        order.remove(4)
    return tuple(race.Row(*key, event, *([0]*20)) for event in order)


class ThreeLanderTests(unittest.TestCase):
    def test_partition_keeps_each_order_and_both_parent_choices(self):
        grid = {(a, b, p, t) for a in (1, 2) for b in (3, 4)
                for p in (0, a) for t in (0, 1, 2, 3) if t != 3 or b == 4}
        self.assertEqual(race.NATIVE | race.DRIVEN, grid)
        self.assertFalse(race.NATIVE & race.DRIVEN)
        for keys in (race.NATIVE, race.DRIVEN):
            self.assertEqual(len(keys), 14)
            self.assertEqual({(a, b, t) for a, b, _, t in keys}, {k[:2]+k[3:] for k in grid})
            for b, t in {(k[1], k[3]) for k in grid}:
                self.assertEqual({p == 0 for _, h, p, i in keys if (h, i) == (b, t)}, {False, True})

    def test_every_boundary_is_observed_once_in_order(self):
        histories = [history(k) for k in race.GRID]
        self.assertEqual(set(race.index(histories)), race.GRID)
        for rows in histories:
            key = rows[0][:4]
            for i, row in enumerate(rows):
                bad = [rows[:i]+rows[i+1:], rows[:i]+(row,)+rows[i:],
                       rows[:i]+(row._replace(parent=7),)+rows[i:], tuple(reversed(rows))]
                for changed in bad:
                    with self.subTest(key=key, i=i), self.assertRaises(SystemExit):
                        race.index([changed], {key})
        for bad in (histories[:-1], histories+[histories[0]], [()]):
            with self.assertRaises(SystemExit):
                race.index(bad)

    def test_only_inputs_reach_the_driver_and_native_is_independent(self):
        model = {k: history(k) for k in race.GRID}
        for native in (False, True):
            keys = race.NATIVE if native else race.DRIVEN
            with patch.object(race, "run_case") as run, patch.object(race, "parse") as parse:
                parse.return_value = [model[k] for k in keys]
                result = race.observe(Path("client"), "binary", {}, None if native else model)
                self.assertEqual(result.keys(), keys)
                self.assertEqual(run.call_args.args[-1], None if native else sorted(keys))
                parse.return_value = list(model.values())
                with self.assertRaises(SystemExit):
                    race.observe(Path("client"), "binary", {}, None if native else model)
        with self.assertRaises(SystemExit):
            race.observe(Path("client"), "binary", {}, {})

    def test_hidden_root_does_not_change_either_inbox_mask(self):
        key = (1, 3, 1, 1)
        rows = tuple(r._replace(records=13, signals=13, parent3=1, parent4=3,
                                final_records=13 if r.event == 9 else 0,
                                final_signals=13 if r.event == 9 else 0)
                     if r.event >= 5 else r for r in history(key))
        hidden = tuple(r._replace(signals=r.signals & ~4, final_signals=r.final_signals & ~4)
                       for r in rows)
        self.assertIn(hidden, set(race.controls({key: rows})))

    def test_paid_recheck_cannot_be_dropped_or_moved_before_the_receipt(self):
        key = (2, 4, 0, 1)
        rows = tuple(r._replace(snapshot=2, local_receipt=1) if r.event in (5, 7) else r
                     for r in history(key))
        controls = list(race.controls({key: rows}))
        self.assertEqual(len(controls), len(set(controls)))
        for i, r in enumerate(rows):
            if r.snapshot == 2:
                for altered in (0, 1):
                    self.assertIn(race.changed(rows, i, snapshot=altered), controls)

    def test_controls_include_unchanged_tip_with_wrong_links_and_fee(self):
        key = (1, 3, 0, 1)
        rows = tuple(r._replace(local_nonce=1, local_receipt=4, included=4, records=13,
                                parent3=1, parent4=3) if r.event >= 5 else r for r in history(key))
        controls = list(race.controls({key: rows}))
        self.assertEqual(len(controls), len(set(controls)))
        self.assertNotIn(rows, controls)
        self.assertIn(tuple(r._replace(parent4=0) for r in rows), controls)
        self.assertIn(tuple(r._replace(records=9, parent3=0, parent4=1)
                            if r.event >= 5 else r for r in rows), controls)
        self.assertIn(tuple(r._replace(local_nonce=0, local_receipt=0) for r in rows), controls)
        for i, row in enumerate(rows):
            self.assertIn(rows[:i]+rows[i+1:], controls)
            for field in race.Row._fields[5:]:
                self.assertIn(race.changed(rows, i, **{field: getattr(row, field) ^ 1}), controls)


if __name__ == "__main__":
    unittest.main()
