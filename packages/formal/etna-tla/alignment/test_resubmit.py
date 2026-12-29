"""Check the schedule boundary of the single-flight lander comparison."""

import unittest
from pathlib import Path
from unittest.mock import patch

import resubmit


def shape(key):
    _, rounds, evict = key
    events = [1, 2] + [3] * rounds + [4, 5] * evict + [6, 7, 8, 9]
    # The cumulative refusal count distinguishes successive ticks.
    return tuple(resubmit.Row(*key, e, 0, events[:i+1].count(3), *([0] * 12))
                 for i, e in enumerate(events))


class ResubmissionTest(unittest.TestCase):
    def test_directions_cover_both_choices_at_each_boundary(self):
        self.assertEqual(resubmit.GRID, {(h, n, d) for h in (0, 2) for n in (0, 1, 2) for d in (0, 1)})
        self.assertFalse(resubmit.DRIVEN & resubmit.NATIVE)
        self.assertEqual(resubmit.GRID, resubmit.DRIVEN | resubmit.NATIVE)
        for keys in (resubmit.DRIVEN, resubmit.NATIVE):
            self.assertEqual(len(keys), 6)
            for i in range(3):
                pairs = {key[:i]+key[i+1:] for key in keys}
                self.assertEqual(pairs, {key[:i]+key[i+1:] for key in resubmit.GRID})

    def test_check_all_observations_including_second_estimate_and_eviction(self):
        histories = [shape(key) for key in resubmit.GRID]
        resubmit.index(histories)
        for bad in (histories[1:], histories + histories[:1], [()]):
            with self.assertRaises(SystemExit):
                resubmit.index(bad)
        for rows in histories:
            key = rows[0][:3]
            for i, row in enumerate(rows):
                for bad in (rows[:i] + rows[i+1:], rows[:i] + (row,) + rows[i:],
                            rows[:i] + (row._replace(prefix=7),) + rows[i+1:]):
                    with self.subTest(key=key, i=i), self.assertRaises(SystemExit):
                        resubmit.index([bad], {key})

    def test_native_receives_no_schedule_and_driven_only_gets_inputs(self):
        model = {key: shape(key) for key in resubmit.GRID}
        for native in (False, True):
            keys = resubmit.NATIVE if native else resubmit.DRIVEN
            with patch.object(resubmit, "run_case") as run, patch.object(resubmit, "parse") as parse:
                parse.return_value = [model[key] for key in keys]
                resubmit.observe(Path("client"), "binary", {}, None if native else model)
                self.assertEqual(run.call_args.args[-1], None if native else sorted(keys))
                parse.return_value = list(model.values())
                with self.assertRaises(SystemExit):
                    resubmit.observe(Path("client"), "binary", {}, None if native else model)
        with self.assertRaises(SystemExit):
            resubmit.observe(Path("client"), "binary", {}, {})

    def test_different_receipt_or_duplicate_payment_with_same_tip(self):
        key = (2, 2, 1)
        rows = tuple(row._replace(receipt=2, nonce=1, paid=1, included=4)
                     if row.event >= 6 else row for row in shape(key))
        bad = list(resubmit.controls({key: rows}))
        self.assertNotIn(rows, bad)
        self.assertEqual(len(set(bad)), len(bad))
        for change in (dict(receipt=1), dict(nonce=2, paid=2)):
            wrong = tuple(row._replace(**change) if row.event >= 6 else row for row in rows)
            self.assertIn(wrong, bad)
        for i in range(len(rows)):
            self.assertIn(rows[:i]+rows[i+1:], bad)
            for field in resubmit.Row._fields[4:]:
                self.assertIn(resubmit.changed(rows, i, **{field: getattr(rows[i], field) ^ 1}), bad)


if __name__ == "__main__":
    unittest.main()
