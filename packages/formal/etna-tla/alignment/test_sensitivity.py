"""The rule probes must fail for the intended reason on isolated copies."""

import json
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import check
import sensitivity
from sensitivity import SUITES, edit, expected


REPLAY_VARIANTS = [
    ("PersistenceTrace", "InitialPersistence"),
    ("PromotionTrace", "InitialPromotion"),
]


class SensitivityTest(unittest.TestCase):
    def test_staking_probes_cover_each_projection_of_the_registration_lifecycle(self):
        for module in ("BondTrace", "SeatRaceTrace", "ForfeitTrace",
                       "WithdrawalTrace", "RegistrationTrace"):
            with self.subTest(module=module):
                self.assertIn(module, SUITES)
                self.assertIn(module, sensitivity.BASELINES)

    def test_progress_probes_change_one_rule_in_each_temporal_module(self):
        modules = {p.stem for p in check.HERE.glob("*Trace.cfg")
                   if any(line.startswith("PROPERT") for line in p.read_text().splitlines())}
        self.assertEqual(modules, set(check.PROGRESS))
        self.assertEqual(modules, set(sensitivity.FAIRNESS))
        for module, fairness in sensitivity.FAIRNESS.items():
            with self.subTest(module=module):
                check.require_property(module, (check.HERE / f"{module}.cfg").read_text())
                source = (check.HERE / f"{module}.tla").read_text()
                changes = list(sensitivity.progress_changes(module))
                counts = {"ProofSuccessTrace": 3, "HostRestartTrace": 3, "SameBlockTrace": 5,
                          "PendingTrace": 5, "CollectionTrace": 3, "ReferenceTrace": 5,
                          "ThreeLanderTrace": 5, "ResubmitTrace": 8, "PeerPoolTrace": 4,
                          "PeerHeadTrace": 3, "ReorgTrace": 4, "LanderReorgTrace": 5,
                          "SnapshotReorgTrace": 4, "FinalReorgTrace": 4, "RecoveryReorgTrace": 4,
                          "RecoveryNodeTrace": 4, "RecoveryLagTrace": 4,
                          "RecoveryVoteTrace": 6, "RecoveryQuorumTrace": 7,
                          "RecoveryRoundsTrace": 7, "RecoveryFreshTrace": 8,
                          "RecoveryConfirmTrace": 6, "RecoveryRolloverTrace": 15,
                          "RecoveryFinalityTrace": 13, "RecoveryStoreTrace": 17,
                          "RecoveryEngineTrace": 6, "RecoveryJointTrace": 10,
                          "RecoveryCatchupTrace": 15, "RecoveryReturnTrace": 11,
                          "RecoveryViewsTrace": 17, "RecoveryBranchTrace": 7,
                          "RecoveryWeightTrace": 7, "RecoveryThresholdTrace": 7,
                          "RecoveryRosterTrace": 7, "RecoveryOfflineTrace": 15,
                          "RecoveryKeyReturnTrace": 12}
                self.assertEqual(len(changes), counts.get(module, 1))
                for i, (_, old, new) in enumerate(changes):
                    mutated = edit(source, old, new)
                    self.assertEqual(fairness in mutated, i != 0)
                    for bad in (source.replace(old, ""), source + old):
                        with self.assertRaises(ValueError):
                            edit(bad, old, new)

    def test_only_the_named_property_may_be_active(self):
        good = "PROPERTY SuccessProgress\n"
        for bad in ("", "PROPERTY Other\n", good * 2, good + "PROPERTIES Other\n",
                    good + "  Other\n", good + "PROPERTY Other\n"):
            with self.subTest(config=bad), self.assertRaisesRegex(SystemExit, "SuccessProgress"):
                check.require_property("ProofSuccessTrace", bad)

    def test_require_a_complete_temporal_counterexample(self):
        lines = ["Error: Temporal properties were violated.",
                 "Error: The following behavior constitutes a counter-example:",
                 "State 1: <Initial predicate>",
                 "Finished checking temporal properties in 00s"]
        output = "\n".join(lines)
        self.assertTrue(sensitivity.counterexample(13, output))
        for code in (0, 12, 14):
            self.assertFalse(sensitivity.counterexample(code, output))
        for line in lines:
            self.assertFalse(sensitivity.counterexample(13, output.replace(line, "")))
        for bad in ("prefix " + output, output.replace("violated.", "violated. extra"),
                    "Error: Bad syntax\n" + output):
            self.assertFalse(sensitivity.counterexample(13, bad))

    def test_progress_requires_the_matching_baseline_in_full_and_focused_runs(self):
        cases = [(module, suite[0]) for module, suite in SUITES.items() if module in check.PROGRESS]
        cases += [("PersistenceTrace", "InitialPersistence"), ("PromotionTrace", "InitialPromotion")]
        for selected in [None, *check.PROGRESS]:
            args = ["--module", selected] if selected else []
            with patch("sys.argv", ["sensitivity.py", __file__, *args]), \
                    patch("sensitivity.probe") as probe:
                sensitivity.main()
            actual = [(c.args[1:], c.kwargs.get("change")) for c in probe.call_args_list
                      if len(c.args) == 3 and c.args[1] in check.PROGRESS]
            expected = [(case, change) for case in cases if not selected or case[0] == selected
                        for change in [None, *sensitivity.progress_changes(case[0])]]
            self.assertEqual(actual, expected)

    def test_each_change_selects_one_rule_in_its_own_module(self):
        for module, (_, invariant, changes) in SUITES.items():
            with self.subTest(module=module):
                self.assertIn(f"INVARIANT {invariant}", (check.HERE / f"{module}.cfg").read_text().splitlines())
                self.assertTrue(changes)
                self.assertEqual(len(changes), len({change[0] for change in changes}))
                for _, old, new in changes:
                    source = (check.HERE / f"{module}.tla").read_text()
                    self.assertNotEqual(edit(source, old, new), source)

    def test_edited_trace_is_isolated_even_on_failure(self):
        path = check.HERE / "RolloutTrace.tla"
        before = path.read_text()
        with self.assertRaisesRegex(RuntimeError, "aborted"):
            with check.trace_run("tools.jar", "Upgrade", "RolloutTrace", None) as (root, command):
                self.assertFalse((root / path.name).samefile(path))
                self.assertEqual(command[-1], "RolloutTrace")
                self.assertEqual((root / path.name).read_text(), before)
                self.assertTrue((root / "UpgradeSchedule.tla").is_file())
                self.assertIn("Exporting == TRUE", (root / "TraceData.tla").read_text())
                (root / path.name).write_text("changed")
                self.assertEqual(path.read_text(), before)
                raise RuntimeError("aborted")
        self.assertFalse(root.exists())

    def test_no_missing_ambiguous_or_inert_change(self):
        for args in (("keep", "bad", "ok"), ("x x", "x", "y"), ("x", "x", "x")):
            with self.assertRaises(ValueError):
                edit(*args)

    def test_every_baseline_checks_the_entire_export_grid(self):
        from sensitivity import BASELINES
        self.assertEqual(set(SUITES), set(BASELINES))
        for module, (_, validate) in BASELINES.items():
            with self.subTest(module=module), self.assertRaises(SystemExit):
                validate([])

    def test_baseline_needs_observations_beyond_the_input_grid(self):
        from test_proposer import REPLAY, STOCK
        from test_resume_chain import histories

        # Keep every input and both overlap replies. A client observation
        # can be indexed for comparison even if the TLC export must fail.
        gap = sensitivity.peer_gap
        peer = sensitivity.pruned_peer
        rpc = sensitivity.anchor_rpc
        resume = sensitivity.resume_chain
        cases = {
            "ProposerTrace": (sensitivity.proposer.index, [STOCK[::2], REPLAY]),
            "ResumeChainTrace": (resume.index, [rows[:5] + rows[6:]
                                                for rows in histories(resume.EXPORTED)]),
            "PeerGapTrace": (gap.index, [(gap.Row(*key, 1, key[0], 1, *([0] * 9)),)
                                         for key in gap.EXPORT]),
            "PrunedPeerTrace": (peer.index, [
                tuple(peer.Row(*key, 4, key[0], source, *([0] * 12)) for source in (1, 2))
                for key in peer.INPUTS]),
            "AnchorRpcTrace": (rpc.histories, [
                tuple(rpc.Row(mode, i, 1, reply, 0, 0, 0, 0, 0)
                      for i, reply in enumerate(replies, 1))
                for mode, replies in rpc.DRIVEN.items()]),
        }
        for module, (index, logs) in cases.items():
            with self.subTest(module=module):
                index(logs)
                with self.assertRaises(SystemExit):
                    sensitivity.BASELINES[module][1](logs)

    def test_archive_baseline_rejects_one_missing_schedule(self):
        from sensitivity import BASELINES
        row, validate = BASELINES["RemoteArchiveTrace"]
        logs = [tuple(row(2, 2, i, *([0] * (len(row._fields)-3))) for i in range(1, 10))]
        with self.assertRaisesRegex(SystemExit, "Missing archive inputs"):
            validate(logs)
        output = json.dumps("ETNA " + json.dumps(logs[0])) + "\n"
        output += "Model checking completed. No error has been found."
        with patch("sensitivity.subprocess.run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = output
            with self.assertRaisesRegex(SystemExit, "Missing archive inputs"):
                sensitivity.probe(Path("tools.jar"), "RemoteArchiveTrace", "Settlement")

    def test_clean_export_exercises_the_validator_without_rerunning_tlc(self):
        from test_proposer import REPLAY, STOCK

        module = "ProposerTrace"
        row, validate = sensitivity.BASELINES[module]
        output = "".join(json.dumps("ETNA " + json.dumps(log)) + "\n" for log in (REPLAY, STOCK))
        output += "Model checking completed. No error has been found."

        def probe(callback):
            with patch.dict(sensitivity.BASELINES, {module: (row, callback)}), \
                    patch("sensitivity.subprocess.run") as run:
                run.return_value.returncode = 0
                run.return_value.stdout = output
                sensitivity.probe(Path("tools.jar"), module, "ProposerRestore")
            run.assert_called_once()

        checked = Mock(wraps=validate)
        probe(checked)
        self.assertEqual(checked.call_args_list[0].args, ({STOCK, REPLAY},))
        self.assertEqual(checked.call_count, 1 + 2 + len(STOCK) + len(REPLAY))
        with self.assertRaisesRegex(SystemExit, "ProposerTrace ProposerRestore.*history 1"):
            probe(lambda logs: None)
        with self.assertRaisesRegex(SystemExit, "history 1.*observation 2"):
            probe(sensitivity.proposer.index)

        with self.assertRaisesRegex(ValueError, "unexpected failure"):
            probe(Mock(side_effect=[None, ValueError("unexpected failure")]))
        with self.assertRaisesRegex(SystemExit, "accepted missing history 1"):
            probe(Mock(side_effect=[None, SystemExit(0)]))

    def test_check_exports_renumbers_zero_based_steps_and_rounds(self):
        from test_recovery_finality import make
        from test_recovery_store import trace

        for module, runner, rows in (
            ("RecoveryFinalityTrace", sensitivity.recovery_finality, make(4, 4, 0)),
            ("RecoveryStoreTrace", sensitivity.recovery_store, trace(4, 1, 0, 2, 1)),
        ):
            row, validate = sensitivity.BASELINES[module]
            field = "round" if module == "RecoveryFinalityTrace" else "step"
            key = rows[0][:row._fields.index(field)]
            output = json.dumps("ETNA " + json.dumps(rows))
            checked = Mock(wraps=validate)
            with self.subTest(module=module), patch.object(runner, "GRID", {key}), \
                    patch.dict(sensitivity.BASELINES, {module: (row, checked)}):
                sensitivity.check_exports(module, "Store", output)
                calls = [c.args[0] for c in checked.call_args_list]
                for i in range(len(rows) - 1):
                    shifted = rows[:i] + tuple(r._replace(**{field: n})
                                               for n, r in enumerate(rows[i+1:], i))
                    self.assertIn({shifted}, calls)

    def test_renumbered_rpc_omissions_cannot_hide_behind_consecutive_steps(self):
        from test_anchor_rpc import fixture

        rows = fixture()
        module = "AnchorRpcTrace"
        rpc = sensitivity.anchor_rpc
        row, validate = sensitivity.BASELINES[module]
        output = json.dumps("ETNA " + json.dumps(rows))
        with patch.dict(rpc.DRIVEN, {1: (4,)}, clear=True):
            checked = Mock(wraps=validate)
            with patch.dict(sensitivity.BASELINES, {module: (row, checked)}):
                sensitivity.check_exports(module, "Anchor", output)
            self.assertEqual(checked.call_count, 2 + len(rows) + len(rows) - 1)
            # Keep the reopen check, but require only consecutive RPC numbers.
            def loose(logs):
                for trace in rpc.histories(logs).values():
                    if trace[-1].event != 8:
                        raise SystemExit("missing reopen")

            with patch.dict(sensitivity.BASELINES, {module: (row, loose)}), \
                    self.assertRaisesRegex(SystemExit, "observation 1.*renumbered"):
                sensitivity.check_exports(module, "Anchor", output)

    def test_reference_baseline_requires_initial_check_and_settlement_before_idle(self):
        from test_reference import history

        ref = sensitivity.reference
        key = (8190, 1, 2)
        first, settled, idle = history(key)
        others = []
        for case in ref.GRID - {key}:
            start, _, end = history(case)
            receipt, outcome = (0, 2) if case[2] == 4 else (1, 3)
            others.append((start._replace(receipt=receipt, outcome=outcome, checkpoint=4),
                           end._replace(step=2)))
        others.extend(ref.changed(history(case), 0, receipt=3) for case in ref.CROSSINGS)
        validate = sensitivity.BASELINES["ReferenceTrace"][1]
        validate([*others, (first, settled, idle)])
        for active in (first, settled):
            logs = [*others, (active._replace(step=1), idle._replace(step=2))]
            ref.group(logs)
            with self.subTest(active=active), self.assertRaises(SystemExit):
                validate(logs)

    def test_exports_only_invokes_each_baseline_once(self):
        with patch("sys.argv", ["sensitivity.py", __file__, "--exports-only"]), \
                patch("sensitivity.probe") as probe:
            sensitivity.main()
        self.assertEqual([call.args[1:] for call in probe.call_args_list],
                         [(name, suite[0]) for name, suite in SUITES.items()] + REPLAY_VARIANTS)

    def test_replay_exports_require_completed_temporal_checks(self):
        output = '"ETNA <<<<1>>>>"\nModel checking completed. No error has been found.'
        with patch("sensitivity.subprocess.run") as run, patch("check.run", return_value=output):
            run.return_value.returncode = 0
            run.return_value.stdout = output
            defaults = [(module, SUITES[module][0]) for module in check.PROGRESS]
            for module, scenario in defaults + REPLAY_VARIANTS:
                with self.subTest(module=module, scenario=scenario):
                    with self.assertRaisesRegex(SystemExit, "temporal"):
                        sensitivity.probe(Path("tools.jar"), module, scenario)
                    with self.assertRaisesRegex(SystemExit, "temporal"):
                        check.tlc(Path("tools.jar"), scenario, module=module)

    def test_only_a_clean_run_with_an_export_is_a_baseline(self):
        done = "Model checking completed. No error has been found."
        output = '"ETNA <<<<1>>>>"\n' + done
        self.assertTrue(expected(0, output, None))
        self.assertFalse(expected(0, done, None))
        self.assertFalse(expected(0, output.splitlines()[0], None))
        self.assertFalse(expected(12, output, None))

    def test_require_the_named_violation_not_just_a_failed_run(self):
        error = "Error: Invariant Durable is violated."
        self.assertTrue(expected(12, error, "Durable"))
        initial = "Error: Invariant Durable is violated by the initial state:"
        self.assertTrue(expected(12, initial, "Durable"))
        self.assertFalse(expected(12, initial, "Order"))
        self.assertFalse(expected(12, initial + " extra", "Durable"))
        self.assertFalse(expected(0, initial, "Durable"))
        for code, output in [(0, error), (12, "Error: Bad syntax"), (12, "prefix " + error),
                             (12, "Error: Invariant Order is violated."), (13, error)]:
            with self.subTest(code=code, output=output):
                self.assertFalse(expected(code, output, "Durable"))
