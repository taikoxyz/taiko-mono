"""Check the collection inputs, poll boundaries and clock controls."""

import unittest
from pathlib import Path
from unittest.mock import patch

import runner_loop as loop


class CollectionTests(unittest.TestCase):
    # The only failed status call starts at second 20. The retry happens
    # at second 40, even though the original deadline is second 25.
    rows = tuple(loop.CollectionRow(2, 20, *values) for values in (
        (1, 0, 20, 0, 1, 0, 1, 3, 0, 0, 0, 0, 1),
        (2, 20, 21, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1),
        (3, 40, 22, 0, 1, 0, 1, 3, 2, 1, 2, 1, 3),
        (4, 60, 30, 0, 3, 1, 1, 3, 0, 0, 0, 0, 3),
    ))

    def test_collection_grids_are_disjoint_and_cover_both_intervals(self):
        both = {(mode, period) for mode in range(9) for period in (10, 20)}
        self.assertEqual(loop.COLLECT_DRIVEN | loop.COLLECT_NATIVE, both)
        self.assertTrue(loop.COLLECT_DRIVEN.isdisjoint(loop.COLLECT_NATIVE))
        self.assertEqual({m for m, _ in loop.COLLECT_DRIVEN}, set(range(9)))
        self.assertEqual({m for m, _ in loop.COLLECT_NATIVE}, set(range(9)))
        self.assertIn((2, 20), loop.COLLECT_NATIVE)

    def test_a_success_separates_two_outages_even_after_landing(self):
        rows = tuple(r._replace(mode=8) for r in self.rows)
        # With 20-second polls the second error follows the landing. It
        # must be retained in the history, then followed by a real idle poll.
        outage = rows[-1]._replace(available=0, tip=0)
        complete = rows[:-1] + (outage, rows[-1]._replace(now=80, event=5))
        key = (8, 20)
        self.assertIn(key, loop.COLLECT_NATIVE)
        actual = loop.collection_index([complete], {key})
        with self.assertRaises(SystemExit):
            loop.collection_index([complete[:-1]], {key})
        with self.assertRaises(SystemExit):
            loop.collection_index([loop.changed(complete, 2, sends=0)], {key})
        for at, available in ((3, 1), (4, 0)):
            with self.subTest(at=at), self.assertRaises(SystemExit):
                loop.collection_index([loop.changed(complete, at, available=available)], {key})
        edits = list(loop.collection_controls(actual))
        self.assertIn(loop.changed(complete, -1, now=90), edits)
        self.assertEqual(len(edits), len(set(edits)))

    def test_collection_sends_only_mode_and_poll_interval(self):
        client = Path("sample")
        with patch("runner_loop.lander") as run, patch("runner_loop.parse", return_value=[self.rows]):
            # Changing TLC observations leaves the controls sent to Rust unchanged.
            with patch("runner_loop.COLLECT_DRIVEN", {(2, 20)}):
                for expected in (self.rows, self.rows[:1]):
                    loop.observe_collection(client, {(2, 20): expected})
                    self.assertEqual(run.call_args.args, (client, "collection", [(2, 20)]))
            with patch("runner_loop.COLLECT_NATIVE", {(2, 20)}):
                self.assertEqual(loop.observe_collection(client), {(2, 20): self.rows})
                self.assertIsNone(run.call_args.args[-1])

    def test_require_a_complete_poll_history_including_the_idle_poll(self):
        rows = self.rows
        for values in ([], [rows, rows], [rows[:-1]], [rows[1:]], [rows[::-1]],
                       [loop.changed(rows, 2, period=10)], [rows[0:1] + rows[2:]]):
            with self.subTest(values=values), self.assertRaises(SystemExit):
                loop.collection_index(values, {(2, 20)})
        self.assertEqual(loop.collection_index([rows], {(2, 20)}), {(2, 20): rows})

    def test_inherited_deadline_control_preserves_the_outage_and_event_order(self):
        rows = tuple(loop.CollectionRow(5, 20, *values) for values in (
            (1, 0, 20, 0, 1, 0, 1, 3, 0, 0, 0, 0, 1),
            (2, 20, 21, 1, 1, 0, 0, 0, 0, 0, 0, 0, 1),
            (3, 40, 22, 1, 1, 0, 1, 3, 0, 0, 0, 0, 1),
            (4, 60, 22, 1, 1, 0, 1, 3, 0, 0, 0, 0, 1),
            (5, 65, 22, 1, 1, 0, 1, 3, 2, 1, 2, 1, 3),
            (6, 85, 30, 1, 3, 1, 1, 3, 0, 0, 0, 0, 3),
        ))
        early = rows[:2] + (rows[4]._replace(event=3, now=40), rows[5]._replace(event=4, now=60))
        probes = list(loop.collection_controls({(5, 20): rows}))
        self.assertIn(early, probes)
        # The schedule alone cannot distinguish an inherited deadline.
        self.assertEqual(loop.collection_index([early], {(5, 20)}), {(5, 20): early})

    def test_shift_both_landing_and_idle_poll_to_the_pre_error_deadline(self):
        rows = self.rows
        probes = list(loop.collection_controls({(2, 20): rows}))
        self.assertNotIn(rows, probes)
        self.assertEqual(len(probes), len(set(probes)))
        self.assertIn(rows[:2] + tuple(r._replace(now=r.now-15) for r in rows[2:]), probes)
        self.assertIn(loop.changed(rows, 1, available=1), probes)
        self.assertIn(loop.changed(rows, 2, blocks=3), probes)
        self.assertIn(rows[:-1], probes)
