"""Keep pending estimates distinct from paid landings and finality."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import pending


def history(rounds, keep):
    # Only the schedule belongs to the input. Invented columns stand for
    # observations and must never be forwarded to the implementation.
    events = [1, 2] + [3] * rounds + [4] + ([5] if keep == 0 else []) + [6, 7, 8]
    return tuple(pending.Row(rounds, keep, event, *([i] * 16))._replace(
        simulated=2 if event in (2, 3, 5) else 0, included=0, proofs=1,
        outcome=3 if event == 7 else 0)
        for i, event in enumerate(events))


class PendingTests(unittest.TestCase):
    def test_each_direction_crosses_both_decisions_and_counts(self):
        self.assertEqual(pending.NATIVE, {(1, 1), (2, 0)})
        self.assertEqual(pending.DRIVEN, {(1, 0), (2, 1)})
        logs = [history(*key) for key in pending.DRIVEN | pending.NATIVE]
        model = pending.index(logs)
        self.assertEqual(sum(map(len, model.values())), 32)
        for key, rows in model.items():
            others = [t for t in logs if t != rows]
            for broken in ([], [rows, rows], [rows[:-1]], [rows[:2] + rows[3:]],
                           [rows[:2] + rows[-1:] + rows[2:-1]],
                           [rows[:-1] + (rows[-1]._replace(keep=1-key[1]),)]):
                with self.subTest(key=key, broken=broken), self.assertRaises(SystemExit):
                    pending.index(others + broken)

    def test_tlc_only_supplies_refusal_count_and_rival_disposition(self):
        client = Path("client")
        logs = pending.index([history(*key) for key in pending.DRIVEN | pending.NATIVE])
        for driven in (False, True):
            expected = pending.DRIVEN if driven else pending.NATIVE
            for changed in (False, True):
                model = {k: tuple(r._replace(outcome=99, sends=99) for r in rows)
                         if changed else rows for k, rows in logs.items()}
                with patch("pending.run_case") as run, patch("pending.parse") as parse:
                    parse.return_value = [logs[k] for k in expected]
                    result = pending.observe(client, "test", {}, model if driven else None)
                    self.assertEqual(result, {k: logs[k] for k in expected})
                    self.assertEqual(run.call_args.args[-1], sorted(expected) if driven else None)
                with patch("pending.run_case"), patch("pending.parse", return_value=list(logs.values())):
                    with self.assertRaises(SystemExit):
                        pending.observe(client, "test", {}, model if driven else None)

    def test_pending_uses_a_separate_target_without_overriding_miner_order(self):
        with TemporaryDirectory() as work, \
                patch("proof_success.stage_native") as stage, \
                patch("overlap_trust.estimate_dependencies"), \
                patch("overlap_trust.build_race") as build:
            client = Path(work)
            tests = client / "crates/lander/tests"
            dest = tests / "formal"
            dest.mkdir(parents=True)
            (tests / "formal_service.rs").write_text("mod support;\n")
            stage.return_value = tests
            pending.overlap_trust.build_peer(client, "pin", "pending")
            stage.assert_called_once_with(client, "pin")
            build.assert_called_once_with(client, "formal_pending")
            self.assertEqual([p.name for p in tests.glob("*.rs")], ["formal_pending.rs"])
            self.assertIn("mod pending;", (dest / "overlap_trust.rs").read_text())
            self.assertFalse((dest / "same_block.rs").exists())
            self.assertEqual((dest / "pending.rs").read_bytes(),
                             (pending.HERE / "pending.rs").read_bytes())

    def test_controls_distinguish_an_extra_refusal_from_a_second_proof(self):
        logs = {key: history(*key) for key in pending.NATIVE}
        controls = list(pending.controls(logs))
        self.assertEqual(len(controls), len(set(controls)))
        self.assertFalse(set(controls).intersection(logs.values()))
        rows = logs[2, 0]
        self.assertIn(rows[:3] + rows[4:], controls)
        self.assertIn(tuple(r._replace(outcome=2) if r.event == 7 else r for r in rows), controls)
        self.assertIn(tuple(r._replace(proofs=2) if r.event >= 5 else r for r in rows), controls)
