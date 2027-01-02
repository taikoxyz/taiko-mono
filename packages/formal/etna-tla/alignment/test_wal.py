"""Check the request and queue observations in the interrupted round."""

import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import key_retry
import restart
import sensitivity


class WalTraceTest(unittest.TestCase):
    def setUp(self):
        row = restart.WalRow
        self.kept = (
            row(1, 1, 1, 0, 0, 0, 0, 0),
            row(1, 2, 0, 0, 0, 1, 2, 0),
            row(1, 3, 1, 0, 0, 2, 1, 0),
            row(1, 4, 1, 0, 0, 0, 0, 1),
            row(1, 5, 1, 1, 0, 0, 0, 0),
            row(1, 6, 0, 1, 0, 0, 0, 0),
            row(1, 7, 2, 1, 2, 0, 0, 0),
        )
        self.missing = (
            row(2, 1, 1, 0, 0, 0, 0, 0),
            row(2, 4, 0, 0, 0, 0, 0, 0),
            row(2, 5, 0, 2, 0, 0, 0, 0),
            row(2, 6, 0, 2, 0, 0, 0, 0),
            row(2, 7, 2, 2, 2, 0, 0, 0),
        )

    def test_checked_export_distinguishes_the_marker_and_both_callbacks(self):
        row, validate = sensitivity.BASELINES["WalTrace"]
        self.assertIs(row, restart.WalRow)
        expected = restart.index([self.kept, self.missing], restart.WAL)
        self.assertEqual(validate([self.missing, self.kept]), expected)
        for alternate in (self.kept[:1] + self.kept[2:], self.kept[:2] + self.kept[3:],
                          self.kept[:3] + self.kept[4:], self.kept[:1] + self.kept[2:3] +
                          self.kept[1:2] + self.kept[3:]):
            with self.subTest(alternate=alternate), self.assertRaises(SystemExit):
                validate([alternate, self.missing])

    def test_controls_separate_a_saved_reply_from_a_queued_vote(self):
        logs = restart.index([self.kept, self.missing], restart.WAL)
        bad = list(restart.wal_controls(logs))
        self.assertEqual(len(set(bad)), len(bad))
        self.assertFalse(set(bad).intersection(logs.values()))
        for trace, i, change in (
            (self.kept, 1, {"reply": 1}), (self.kept, 2, {"reply": 2}),
            (self.kept, 2, {"queued": 1}), (self.kept, 3, {"queued": 0}),
            (self.missing, 1, {"queued": 1}),
        ):
            self.assertIn(restart.changed(trace, i, **change), bad)

    def test_service_run_requires_both_marker_modes_and_their_observations(self):
        output = "\n".join((
            "ETNA " + json.dumps(self.kept),
            "ETNA " + json.dumps(self.missing),
            "--- PASS: TestEtnaWALService (0.02s)",
            "    --- PASS: TestEtnaWALService/retained (0.01s)",
            "    --- PASS: TestEtnaWALService/missing (0.01s)",
        ))
        self.assertEqual(key_retry.wal_output(output), restart.index([self.kept, self.missing], restart.WAL))
        for line in output.splitlines():
            with self.subTest(omitted=line), self.assertRaises(SystemExit):
                key_retry.wal_output(output.replace(line, ""))
        with self.assertRaises(SystemExit):
            key_retry.wal_output(output + "\nETNA " + json.dumps(self.kept))

    def test_stage_wal_keeps_stock_sources_and_refuses_a_collision(self):
        with TemporaryDirectory() as temp:
            work = Path(temp)
            tree = work / "engine"
            consensus = tree / "consensus"
            consensus.mkdir(parents=True)
            sentinel = consensus / "etna_wal.go"
            sentinel.write_text("upstream")
            with self.assertRaisesRegex(SystemExit, "etna_wal.go"):
                key_retry.stage_wal(work, tree)
            self.assertEqual(sentinel.read_text(), "upstream")
            self.assertFalse((work / "wal_service_test.go").exists())
            sentinel.unlink()
            key_retry.stage_wal(work, tree)
            source = key_retry.HERE.parent / "comet/testdata"
            for name in ("prevote", "wal"):
                self.assertEqual((consensus / f"etna_{name}.go").read_bytes(),
                                 (source / f"{name}_test.go").read_bytes())
            restore = (source / "restore_test.go").read_text()
            self.assertEqual((work / "etna_restore_test.go").read_text(),
                             restore.replace("package consensus_test\n", "package main\n", 1))
            self.assertEqual((work / "wal_service_test.go").read_bytes(),
                             (key_retry.HERE / "testdata/wal_service_test.go").read_bytes())
