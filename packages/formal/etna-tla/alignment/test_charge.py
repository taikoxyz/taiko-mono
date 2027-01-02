"""A signed parent is only counted if the successor includes it."""

import json
import unittest
from pathlib import Path
from unittest.mock import patch

import charge


def story(node, direct, missed):
    return tuple(charge.Row(node, direct, step, direct if step == 1 else int(step == 2),
                            h, missed if h == 227 else 0, *([0] * 11))
                 for h in charge.devnet.PENALTY_HEIGHTS
                 for step in ((1, 2) if h == 227 else (0,)))


def choices():
    return [story(4, 0, 1), story(4, 1, 0), story(4, 1, 1)]


class ChargeTests(unittest.TestCase):
    def test_prompt_relay_may_still_miss_but_a_held_vote_cannot_count(self):
        samples = choices()
        grouped = charge.group(samples)
        self.assertEqual(set(grouped), {(4, 0), (4, 1)})
        self.assertEqual(set(grouped[4, 1]), {0, 1})
        for i in range(len(samples)):
            with self.assertRaises(SystemExit):
                charge.group(samples[:i] + samples[i+1:])
        for extra in [story(4, 0, 0), *samples, story(5, 0, 1)]:
            with self.assertRaises(SystemExit):
                charge.group([*samples, extra])

    def test_keep_the_confirmation_and_late_release_of_one_vote_together(self):
        a, b, _ = choices()
        self.assertEqual(len(a), 46)
        for bad in ((), a[:-1], a[1:], a[:3] + a[4:], a[:3] + a[2:],
                    a[:3] + a[4:5] + a[3:4] + a[5:], a[:4] + b[4:],
                    a[:2] + (a[2]._replace(missed=2),) + a[3:]):
            with self.assertRaises(SystemExit):
                charge.index([bad, b], charge.DRIVEN)
        with self.assertRaises(SystemExit):
            charge.index([a, b, b], charge.DRIVEN)
        with self.assertRaises(SystemExit):
            charge.index([a], charge.DRIVEN)

    def test_select_by_observed_first_vote_only(self):
        samples = choices()
        grouped = charge.group(samples)
        for prompt in samples[1:]:
            actual = charge.index([samples[0], prompt], charge.DRIVEN)
            bad = prompt[:3] + (prompt[3]._replace(receipt=0),) + prompt[4:]
            actual[4, 1] = bad
            self.assertEqual(charge.select(grouped, actual)[4, 1], prompt)
            self.assertNotEqual(charge.select(grouped, actual), actual)

    def test_need_at_least_one_counted_positive_control(self):
        def logs(node, missed):
            return {(node, d): story(node, d, missed if d else 1) for d in (0, 1)}
        with self.assertRaises(SystemExit):
            charge.require_contrast(logs(4, 1), logs(5, 1))
        for a, b in ((0, 1), (1, 0), (0, 0)):
            charge.require_contrast(logs(4, a), logs(5, b))

    def test_drive_only_the_input_and_require_the_selected_key(self):
        args = (Path("."), "binary", {})
        with patch.object(charge.devnet, "run_case") as invoke:
            invoke.side_effect = ["ETNA " + json.dumps(rows) for rows in choices()[:2]]
            charge.observe(*args, charge.group(choices()))
            self.assertEqual([c.args[-1] for c in invoke.call_args_list], [(4, 0), (4, 1)])
            invoke.reset_mock()
            invoke.side_effect = ["ETNA " + json.dumps(story(5, d, 1 - d)) for d in (0, 1)]
            charge.observe(*args)
            self.assertTrue(all(c.args[-1] is None for c in invoke.call_args_list))
            invoke.side_effect = ["ETNA " + json.dumps(story(5, 1, 0))]
            with self.assertRaises(SystemExit):
                charge.observe(*args)

    def test_controls_span_both_stores_and_the_original_vote(self):
        logs = {(5, d): story(5, d, 1 - d) for d in (0, 1)}
        bad = list(charge.controls(logs))
        self.assertEqual(len(bad), len(set(bad)))
        self.assertFalse(set(bad).intersection(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], bad)
                if row.height in {227, 256, 257, 258, 270, 384, 386}:
                    for field in charge.Row._fields:
                        changed = row._replace(**{field: getattr(row, field) ^ 1})
                        self.assertIn(rows[:i] + (changed,) + rows[i+1:], bad)
