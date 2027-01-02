import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from client import Row, observe, replay


class ClientTest(unittest.TestCase):
    def test_checkpoint_observations_keep_their_fields_after_handover_modes(self):
        schedule = (25, 7, 9, 8, 11, 10)
        rows = [[step, 0, 42, 101, 40, 42, 103, 0] for step in schedule[1:]]
        with patch("client.replay", return_value=[(25, rows)]):
            last = observe(None, {schedule})[schedule][-1]
        self.assertIsInstance(last, Row)
        self.assertEqual((last.pin, last.ready), (103, 0))

    def test_replay_requires_the_compiled_workspace_before_reading_rows(self):
        with TemporaryDirectory(prefix="etna fixture ") as temp:
            client = Path(temp)
            marker = f"ETNA-WORKSPACE {(client / 'crates/abci').resolve()}\n"
            for source in ("", marker * 2, marker.replace("abci", "abci-old"), "other " + marker):
                with self.subTest(source=source), patch("client.run", return_value=source + "ETNA [1]\n"):
                    with self.assertRaisesRegex(SystemExit, "staged workspace"):
                        replay(client, "replay", None)

    @patch.dict(os.environ, RUST_TEST_NOCAPTURE="1")
    def test_marker_runs_with_regular_ignored_and_sync_fixtures(self):
        with TemporaryDirectory() as temp:
            client = Path(temp)
            marker = f"ETNA-WORKSPACE {(client / 'crates/abci').resolve()}\n"
            for suite in ("alignment", "landed"):
                for ignored in (False, True):
                    with self.subTest(suite=suite, ignored=ignored), patch(
                        "client.run", return_value="ETNA [2]\n" + marker,
                    ) as run:
                        rows = replay(client, "fixture", None, suite=suite, ignored=ignored)
                        self.assertEqual(rows, [[2]])
                        command = run.call_args.args[0]
                        self.assertIn(f"app::tests::{suite}::fixture", command)
                        name = "staged_workspace_ignored" if ignored else "staged_workspace"
                        self.assertIn(f"app::tests::alignment::{name}", command)
                        self.assertIn("--exact", command)
                        self.assertEqual("--ignored" in command, ignored)
                        self.assertNotIn("--include-ignored", command)
                        self.assertIn("--show-output", command)
                        self.assertNotIn("--nocapture", command)
                        self.assertNotIn("RUST_TEST_NOCAPTURE", run.call_args.kwargs["env"])
