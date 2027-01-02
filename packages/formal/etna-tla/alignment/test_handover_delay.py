"""Check schedule coverage and successor-confirmed return matching."""

import unittest
from unittest.mock import patch

import handover_delay as delay


def history(node, restart, first):
    rows = []
    count = 0
    for h in range(137, 144):
        fallback = h == 139
        weight = (1 if node == 3 else 0) if fallback else 2
        signed = int(h == 137 or h >= first)
        missed = int(weight > 0 and not signed)
        count = count + 1 if missed else 0
        rows.append(delay.Row(node, restart, h, h - 12, 9 if h == 137 else 8,
                              1 if fallback else 2, 1 if h == 138 else 2, 1 if h == 137 else 2,
                              6 if h <= 138 else 0, weight,
                              137 if h <= restart else h, signed, missed, count,
                              first if h >= first else 0))
    return tuple(rows)


class HandoverDelay(unittest.TestCase):
    def test_index_detects_gaps_and_mixed_schedules(self):
        rows = history(3, 139, 141)
        expected = {(3, 139)}
        self.assertEqual(delay.index([rows], expected), {(3, 139): rows})
        for bad in ([], [()], [rows[:-1]], [rows, rows], [rows[::-1]],
                    [rows[:3] + history(3, 140, 141)[3:]], [history(5, 140, 141)]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                delay.index(bad, expected)

    def test_match_only_canonical_votes_and_require_a_return(self):
        rows = history(3, 139, 141)
        key = (3, 139)
        later = history(3, 139, 143)
        absent = history(3, 139, 144)
        model = {key: {delay.flags(t): t for t in (rows, later, absent)}}
        self.assertEqual(delay.select(model, {key: later}), {key: later})
        mutated = delay.changed(rows, 3, count=0, first=140)
        self.assertEqual(delay.select(model, {key: mutated}), {key: rows})
        for bad in (absent, history(3, 139, 140)):
            with self.assertRaises(SystemExit):
                delay.select(model, {key: bad})

    def test_controls_reject_equal_totals_and_crossed_histories(self):
        logs = {key: history(*key, 142) for key in delay.SCHEDULES}
        bad = delay.controls(logs)
        self.assertFalse(set(bad).intersection(logs.values()))
        self.assertEqual(len(set(bad)), len(bad))
        for rows in logs.values():
            for i, row in enumerate(rows):
                for field, value in row._asdict().items():
                    self.assertIn(delay.changed(rows, i, **{field: value ^ 1}), bad)
        self.assertIn(delay.changed(logs[5, 140], 2, power=1, bit=1, count=2), bad)
        self.assertIn(delay.changed(logs[3, 140], 2, power=0, bit=0, count=0), bad)
        logs[3, 138] = history(3, 138, 139)
        bad = delay.controls(logs)
        self.assertEqual(len(set(bad)), len(bad))

    def test_native_does_not_supply_the_model_schedule(self):
        with patch.object(delay.devnet, "run_case", return_value="output") as run, \
                patch.object(delay.devnet, "decode", return_value=history(3, 140, 142)):
            delay.observe(None, None, {}, (3, 140), native=True)
            self.assertIsNone(run.call_args.args[-1])
            delay.observe(None, None, {}, (3, 140), native=False)
            self.assertEqual(run.call_args.args[-1], (3, 140))

    def test_native_run_can_return_before_fallback(self):
        self.assertEqual(set(delay.SCHEDULES) - delay.DRIVEN, {(3, 138)})
        key = (3, 138)
        for first in (139, 140, 143):
            rows = history(*key, first)
            with patch.object(delay.devnet, "run_case", return_value="output"), \
                    patch.object(delay.devnet, "decode", return_value=rows):
                self.assertEqual(delay.observe(None, None, {}, key, native=True), rows)
        with patch.object(delay.devnet, "run_case", return_value="output"), \
                patch.object(delay.devnet, "decode", return_value=history(*key, 144)), \
                self.assertRaises(SystemExit):
            delay.observe(None, None, {}, key, native=True)

    def test_model_requires_every_return_pattern(self):
        from itertools import product

        paths = []
        for key in delay.SCHEDULES:
            rows = history(*key, 144)
            for votes in product((0, 1), repeat=143 - key[1]):
                paths.append(rows[:-len(votes)] + tuple(
                    row._replace(signed=vote) for row, vote in zip(rows[-len(votes):], votes)))
        groups = delay.group(paths)
        self.assertEqual(sum(map(len, groups.values())), 64)
        for bad in (paths[:-1], paths + [paths[0]], paths + [()]):
            with self.assertRaises(SystemExit):
                delay.group(bad)
