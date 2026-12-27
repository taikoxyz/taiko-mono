import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from client import replay


class ClientTest(unittest.TestCase):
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
