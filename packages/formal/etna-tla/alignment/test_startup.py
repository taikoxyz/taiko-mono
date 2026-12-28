"""Exercise the launch trace boundary without requiring the Rust workspace."""

import unittest
from unittest.mock import patch

import startup


class StartupTest(unittest.TestCase):
    def test_driven_runs_send_only_the_inputs_and_require_every_history(self):
        model = {key: (None,) for key in startup.SCHEDULES}
        with patch.object(startup, "replay", return_value=[]) as replay:
            with self.assertRaisesRegex(SystemExit, "Missing schedules"):
                startup.observe("client", model)
            replay.assert_called_once_with("client", "startup::start", set(model))

    def test_both_sides_of_the_commit_use_the_same_handshake(self):
        self.assertIn((1, 4, 8, 9, 6, 8), startup.SCHEDULES)
        self.assertIn((3, 2, 5, 8, 6, 8, 9, 6, 8), startup.SCHEDULES)

    def test_controls_target_empty_height_zero_and_republication(self):
        opening = startup.Row(1, 4, 64, 3, 1, 1, 1, 0, 64, 0, 0, 0, 0, 64, 1, 1, 0, 0)
        reopened = opening._replace(step=6, finalized=65, withdrawn=1, lookup=0)
        trace = (opening, reopened)
        bad = set(startup.controls({(1, 4, 6): trace}))
        self.assertNotIn(trace, bad)
        self.assertIn((opening._replace(stored=0), reopened), bad)
        self.assertIn((opening, reopened._replace(withdrawn=0)), bad)
        self.assertIn((opening, reopened._replace(anchor=65)), bad)
        self.assertIn((opening, reopened._replace(updates=6)), bad)
        self.assertIn((opening, reopened._replace(bft=1_760_000_768)), bad)
        self.assertIn((opening,), bad)
        self.assertIn((opening._replace(lookup=65), reopened), bad)
        self.assertIn((opening, reopened._replace(after=2)), bad)

    def test_first_open_at_newer_finality_with_both_key_lists(self):
        for mode in (7, 8):
            self.assertIn((mode, 5, 8, 9, 6, 8), startup.SCHEDULES)
        self.assertIn((9, 4, 8, 6, 8, 9), startup.SCHEDULES)
