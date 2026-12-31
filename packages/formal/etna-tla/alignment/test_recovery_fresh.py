"""Require fresh proposals, missing parts and app state to be distinguishable."""

import unittest
from unittest.mock import patch

import recovery_fresh as fresh
from check import changed


def sample(key):
    fields = [0] * (len(fresh.Row._fields) - 6)
    return tuple(fresh.Row(*key, n, *fields) for n in range(1, 19 if key[1] else 15))


class RecoveryFresh(unittest.TestCase):
    def setUp(self):
        self.logs = {key: sample(key) for key in fresh.GRID}

    def test_exact_grid_and_no_unused_stops(self):
        expected = set()
        for old in (0, 1):
            for route in range(9):
                for after in range(2, 11, 2):
                    expected.add((old, 0, route, after, 0))
                    if after == 2 and route not in (0, 4):
                        continue
                    expected.add((old, 1, route, after, 0))
                    if route in (3, 4, 5, 6) and after != 2:
                        expected.add((old, 1, route, after, 1))
                    if route in (6, 7, 8) and after != 2:
                        expected.add((old, 1, route, after, 2))
        self.assertEqual(fresh.GRID, expected)
        self.assertEqual(len(expected), 222)
        self.assertEqual(sum(map(len, self.logs.values())), 3636)

    def test_native_and_inputs_only(self):
        with patch.object(fresh, "replay", return_value=self.logs.values()) as run:
            self.assertEqual(fresh.observe("client"), self.logs)
            self.assertEqual(fresh.observe("client", self.logs), self.logs)
            self.assertEqual([call.args[2] for call in run.call_args_list], [None, fresh.GRID])
            with self.assertRaises(SystemExit):
                fresh.observe("client", {})
            self.assertEqual(run.call_count, 2)

    def test_incomplete_and_duplicate_histories(self):
        rows = self.logs[0, 1, 4, 6, 1]
        for bad in (rows[:-1], rows[:10] + rows[9:10] + rows[11:], changed(rows, 3, stop=0)):
            with self.assertRaises(SystemExit):
                fresh.index((bad if log is rows else log for log in self.logs.values()))
        with self.assertRaises(SystemExit):
            fresh.index([*self.logs.values(), rows])

    def test_replacement_confirmation_and_stop_are_separate(self):
        fresh.check_choices(self.logs)
        key = (0, 1, 4, 6, 1)
        for field in ("header_a", "wait_commit", "cold", "disk6", "superseded"):
            changed_log = changed(self.logs[key], 9, **{field: 1})
            with self.assertRaises(SystemExit):
                fresh.check_choices({**self.logs, key: changed_log})
        # Even a consistent change on both orphan choices and all cutoffs
        # cannot change the common history before the optional stop.
        altered = {k: changed(rows, 9, applied=7) if k[4] else rows
                   for k, rows in self.logs.items()}
        with self.assertRaises(SystemExit):
            fresh.check_choices(altered)

    def test_delayed_commit_cannot_change_an_earlier_observation(self):
        # Change every orphan and cutoff together. This defeats comparison
        # within one route or within a single stop policy.
        for step, match in ((9, lambda k: k[2] >= 6), (11, lambda k: k[2] == 7),
                            (12, lambda k: k[4] == 2)):
            altered = {k: changed(rows, step - 1, entered_two=1) if match(k) else rows
                       for k, rows in self.logs.items()}
            with self.assertRaises(SystemExit):
                fresh.check_choices(altered)

    def test_controls_change_one_observation_and_cover_waiting_commit(self):
        bad = set()
        for trace in fresh.controls(self.logs):
            self.assertNotIn(trace, bad)
            bad.add(trace)
            original = self.logs[trace[0][:5]]
            if trace != original[:-1]:
                self.assertEqual(len(original), len(trace))
                self.assertEqual(sum(x != y for a, b in zip(trace, original)
                                     for x, y in zip(a, b)), 1)
        rows = self.logs[1, 1, 3, 4, 0]
        for step, field in ((4, "superseded"), (6, "placeholder"), (10, "wait_commit"),
                            (12, "header_a"), (13, "nil_seen"), (13, "cold"),
                            (13, "disk6"), (18, "disk")):
            self.assertIn(changed(rows, step - 1, **{field: 1}), bad)
        rows = self.logs[1, 1, 8, 10, 2]
        self.assertIn(changed(rows, 11, prevote_two_x=1), bad)
        rows = self.logs[1, 1, 7, 10, 2]
        for step, field in ((10, "mixed_wait"), (12, "mixed_wait"), (12, "entered_two"),
                            (12, "prevoted_two"), (12, "wait_commit"), (13, "halted"),
                            (13, "prevoted_two")):
            self.assertIn(changed(rows, step - 1, **{field: 1}), bad)
