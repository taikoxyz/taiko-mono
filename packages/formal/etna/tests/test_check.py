"""Regression coverage for the gate's evidence acceptance boundary."""
import hashlib
import importlib.util
import contextlib
import io
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "check.py"
gate = None
if SCRIPT.exists():
    spec = importlib.util.spec_from_file_location("etna_check", SCRIPT)
    gate = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gate)

SUCCESS = (
    "Model checking completed. No error has been found.\n"
    "3 states generated, 2 distinct states found, 0 states left on queue.\n"
    "Finished in 00s\n"
)
VIOLATION = (
    "Error: Invariant CurrentCheckpoint is violated.\n"
    "Error: The behavior up to this point is:\nState 1: <Initial predicate>\n"
    "/\\ checkpoint = 0\nState 2: <Recover>\n/\\ checkpoint = 1\n"
    "3 states generated, 2 distinct states found, 1 states left on queue.\nFinished in 00s\n"
)


class EvidenceAcceptance(unittest.TestCase):
    def setUp(self):
        self.assertIsNotNone(gate, "offline evidence gate is not implemented")

    def test_normal_requires_completed_nonempty_graph_and_success_exit(self):
        self.assertEqual(gate.classify(0, SUCCESS, "PASS", "safety"), "PASS")
        for code, log in ((1, SUCCESS), (0, "Starting..."),
                          (0, SUCCESS.replace("2 distinct", "0 distinct")),
                          (0, SUCCESS + "Error: unexpected failure\n"),
                          (0, SUCCESS + "java.lang.RuntimeException: failed\n")):
            self.assertEqual(gate.classify(code, log, "PASS", "safety"), "ERROR")

    def test_control_requires_exact_invariant_and_invariant_exit_code(self):
        args = (VIOLATION, "INVARIANT CurrentCheckpoint", "control")
        self.assertEqual(gate.classify(12, *args), "CONTROL_CONFIRMED")
        self.assertEqual(gate.classify(0, *args), "ERROR")
        self.assertEqual(gate.classify(12, VIOLATION.replace("CurrentCheckpoint", "TypeOK"),
                                       args[1], args[2]), "ERROR")

    def test_parser_or_evaluation_error_cannot_satisfy_expected_failure(self):
        for extra in ("Parsing or semantic analysis failed.\n", "Error: Attempted to apply undefined operator\n"):
            self.assertEqual(gate.classify(12, VIOLATION + extra,
                                           "INVARIANT CurrentCheckpoint", "control"), "ERROR")

    def test_reachability_is_labeled_as_witness_not_safety(self):
        self.assertEqual(gate.classify(12, VIOLATION,
                                       "INVARIANT CurrentCheckpoint", "witness"), "WITNESS_FOUND")

    def test_expected_failure_requires_a_nonempty_finished_raw_trace(self):
        for incomplete in ("Error: Invariant CurrentCheckpoint is violated.\n",
                           VIOLATION.replace("State 1:", "Missing initial state:"),
                           VIOLATION.replace("Finished in 00s", ""),
                           VIOLATION.replace("2 distinct", "0 distinct")):
            for kind in ("control", "witness"):
                self.assertEqual(gate.classify(12, incomplete,
                                               "INVARIANT CurrentCheckpoint", kind), "ERROR")

    def test_timeout_is_inconclusive_even_after_partial_success_output(self):
        self.assertEqual(gate.classify(None, SUCCESS, "PASS", "safety"), "INCONCLUSIVE")

    def test_case_category_cannot_disguise_expected_failure_as_safety(self):
        with self.assertRaises(ValueError):
            gate.parse_header("\\* EXPECT: INVARIANT CurrentCheckpoint\n\\* KIND: safety\n")
        self.assertEqual(gate.parse_header("\\* EXPECT: PASS\n\\* KIND: safety\n"), ("PASS", "safety"))

    def test_missing_extra_duplicate_or_unknown_cases_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "A--normal.cfg").write_text("example")
            self.assertEqual(gate.case_paths(root, ["A--normal"], None), [root / "A--normal.cfg"])
            for inventory, selected in ((["A--normal", "B--normal"], None),
                                         (["A--normal", "A--normal"], None),
                                         (["A--normal"], ["unknown"]),
                                         (["A--normal"], ["A--normal", "A--normal"])):
                with self.assertRaises(ValueError):
                    gate.case_paths(root, inventory, selected)
            (root / "B--extra.cfg").write_text("example")
            with self.assertRaises(ValueError):
                gate.case_paths(root, ["A--normal"], None)

    def test_source_drift_is_rejected_before_execution(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "SPEC.md"
            source.write_bytes(b"pinned spec\n")
            digest = hashlib.sha256(b"pinned spec\n").hexdigest()
            gate.verify_digest(source, digest)
            source.write_bytes(b"changed spec\n")
            with self.assertRaises(ValueError):
                gate.verify_digest(source, digest)

    def test_effective_cfg_contract_rejects_missing_or_changed_obligations(self):
        normal = ("\\* EXPECT: PASS\n\\* KIND: safety\nSPECIFICATION Spec\n"
                  'CONSTANT Fault = "none"\nCHECK_DEADLOCK FALSE\nINVARIANT Safety\n')
        self.assertEqual(gate.parse_config(normal), ("PASS", "safety"))
        witness = normal.replace("EXPECT: PASS", "EXPECT: INVARIANT DenyOperation").replace(
            "KIND: safety", "KIND: witness").replace("INVARIANT Safety", "INVARIANT DenyOperation")
        self.assertEqual(gate.parse_config(witness), ("INVARIANT DenyOperation", "witness"))
        bad = (normal.replace("INVARIANT Safety\n", ""),
               normal.replace("SPECIFICATION Spec", "SPECIFICATION Init"),
               normal.replace('Fault = "none"', 'Fault = "hidden-fault"'),
               normal.replace("INVARIANT Safety", "INVARIANT Harmless"),
               normal + "CONSTRAINT OnlyOneState\n",
               normal + "VIEW HideState\n",
               normal + "INVARIANT Harmless\n",
               normal.replace("CHECK_DEADLOCK FALSE", "CHECK_DEADLOCK TRUE"),
               witness.replace('Fault = "none"', 'Fault = "hidden-fault"'),
               witness.replace("\nINVARIANT DenyOperation\n", "\nINVARIANT Harmless\n"))
        for text in bad:
            with self.subTest(text=text), self.assertRaises(ValueError):
                gate.parse_config(text)

    def test_relative_output_builds_absolute_paths_for_child_java_cwd(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            package = root / "packages/formal/etna"
            configs = package / "configs"
            configs.mkdir(parents=True)
            source = root / "packages/protocol/docs/etna/SPEC.md"
            source.parent.mkdir(parents=True)
            source.write_bytes(b"spec\n")
            jar = root / "tools.jar"
            jar.write_bytes(b"test-tool")
            (package / "check.py").write_text("snapshot fixture")
            (package / "A.tla").write_text("module fixture")
            (configs / "A--normal.cfg").write_text(
                "\\* EXPECT: PASS\n\\* KIND: safety\nSPECIFICATION Spec\n"
                'CONSTANT Fault = "none"\nCHECK_DEADLOCK FALSE\nINVARIANT Safety\n')
            (package / "source.json").write_text(json.dumps({
                "source_commit": "fixture", "spec_path": "packages/protocol/docs/etna/SPEC.md",
                "spec_sha256": hashlib.sha256(b"spec\n").hexdigest(),
                "tlc_sha256": hashlib.sha256(b"test-tool").hexdigest(), "cases": ["A--normal"]}))

            def child_java(command, **kwargs):
                self.assertTrue(Path(kwargs["cwd"]).is_absolute())
                for option in ("-cp", "-config", "-metadir"):
                    self.assertTrue(Path(command[command.index(option)+1]).is_absolute())
                return subprocess.CompletedProcess(command, 0, SUCCESS.encode())

            argv = ["check.py", "--tlc-jar", str(jar), "--output-dir", "evidence"]
            with contextlib.chdir(root), patch.object(gate, "__file__", str(package / "check.py")), \
                    patch("sys.argv", argv), patch.object(gate.subprocess, "run", side_effect=child_java), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gate.main(), 0)
            self.assertEqual(len(list(root.glob("evidence/*/receipt.json"))), 1)
            # The same end-to-end path must reject a removed safety property
            # before invoking Java, even though its EXPECT header still says PASS.
            config = configs / "A--normal.cfg"
            config.write_text(config.read_text().replace("INVARIANT Safety\n", ""))
            with contextlib.chdir(root), patch.object(gate, "__file__", str(package / "check.py")), \
                    patch("sys.argv", argv), patch.object(gate.subprocess, "run") as java, \
                    contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as rejected:
                    gate.main()
                self.assertEqual(rejected.exception.code, 2)
                java.assert_not_called()

    def test_expectations_are_read_from_executed_snapshot_after_concurrent_edit(self):
        # Schedule a real CFG write at the copy boundary. Only the slow Java
        # subprocess is replaced: this tests receipt acceptance, not TLC.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            package = root / "packages/formal/etna"
            configs = package / "configs"
            configs.mkdir(parents=True)
            source = root / "packages/protocol/docs/etna/SPEC.md"
            source.parent.mkdir(parents=True)
            source.write_bytes(b"spec\n")
            jar = root / "tools.jar"
            jar.write_bytes(b"test-tool")
            (package / "check.py").write_text("snapshot fixture")
            (package / "A.tla").write_text("module fixture")
            config = configs / "A--normal.cfg"
            config.write_text("\\* EXPECT: PASS\n\\* KIND: safety\nSPECIFICATION Spec\n"
                              'CONSTANT Fault = "none"\nCHECK_DEADLOCK FALSE\nINVARIANT Safety\n')
            (package / "source.json").write_text(json.dumps({
                "source_commit": "fixture", "spec_path": "packages/protocol/docs/etna/SPEC.md",
                "spec_sha256": hashlib.sha256(b"spec\n").hexdigest(),
                "tlc_sha256": hashlib.sha256(b"test-tool").hexdigest(), "cases": ["A--normal"]}))
            copyfile = shutil.copyfile

            def scheduled_copy(src, dst):
                if Path(src) == config:
                    config.write_text("\\* EXPECT: INVARIANT CurrentCheckpoint\n\\* KIND: control\n"
                                      'SPECIFICATION Spec\nCONSTANT Fault = "deliberate"\n'
                                      "CHECK_DEADLOCK FALSE\nINVARIANT CurrentCheckpoint\n")
                return copyfile(src, dst)

            argv = ["check.py", "--tlc-jar", str(jar), "--output-dir", str(root / "evidence")]
            finished = subprocess.CompletedProcess([], 0, SUCCESS.encode())
            with patch.object(gate, "__file__", str(package / "check.py")), \
                    patch("sys.argv", argv), patch.object(gate.shutil, "copyfile", scheduled_copy), \
                    patch.object(gate.subprocess, "run", return_value=finished), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(gate.main(), 1)
            receipts = list(root.glob("evidence/*/receipt.json"))
            self.assertEqual(len(receipts), 1)
            row = json.loads(receipts[0].read_text())["cases"][0]
            self.assertEqual((row["expected"], row["kind"], row["outcome"]),
                             ("INVARIANT CurrentCheckpoint", "control", "ERROR"))


if __name__ == "__main__":
    unittest.main()
