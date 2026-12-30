"""The rule probes must fail for the intended reason on isolated copies."""

import json
import unittest
from pathlib import Path
from unittest.mock import patch

import check
import sensitivity
from sensitivity import SUITES, edit, expected


REPLAY_VARIANTS = [
    ("PersistenceTrace", "InitialPersistence"),
    ("PromotionTrace", "InitialPromotion"),
]


class SensitivityTest(unittest.TestCase):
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
                          "SnapshotReorgTrace": 4, "FinalReorgTrace": 4, "RecoveryReorgTrace": 4}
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
