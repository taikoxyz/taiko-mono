"""Regression coverage for the native evidence gate, without executing Go."""

import importlib.util
import json
from pathlib import Path
import stat
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location("native_run", Path(__file__).with_name("run.py"))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

PACKAGE = "taiko.local/etna/native_comet"
TESTS = [
    "TestValidatorUpdateDelay",
    "TestStrictMedianProposal",
    "TestCompatibleMedianValidation",
    "TestMedianExcludesNonCommitVotes",
]
TARGET = "TestCompatibleMedianValidation"
ASSERTION = "legacy block validation: invalid block time."


def event(action, test=None, output=None):
    record = {"Package": PACKAGE, "Action": action}
    if test is not None:
        record["Test"] = test
    if output is not None:
        record["Output"] = output
    return json.dumps(record)


def stream(tests=TESTS, failure=None, diagnostic=ASSERTION):
    lines = [event("start")]
    for test in tests:
        lines.append(event("run", test))
        lines.append(event("output", test, f"=== RUN   {test}\n"))
        status = "pass"
        if test == failure:
            lines.append(event("output", test, f"    native_test.go:197: {diagnostic}\n"))
            status = "fail"
        lines.append(event("output", test, f"--- {status.upper()}: {test} (0.00s)\n"))
        lines.append(event(status, test))
    status = "fail" if failure else "pass"
    lines.extend((event("output", output=f"{status.upper()}\n"), event(status)))
    return "\n".join(lines) + "\n"


class OutcomeTests(unittest.TestCase):
    def test_accepts_complete_passing_inventory(self):
        observed = runner.check_go_output(stream(), "", 0)
        self.assertEqual(observed, dict.fromkeys(TESTS, "pass"))

    def test_control_requires_its_exact_failure_and_all_other_passes(self):
        observed = runner.check_go_output(stream(failure=TARGET), "", 1, (TARGET, ASSERTION))
        self.assertEqual(observed[TARGET], "fail")
        with self.assertRaisesRegex(ValueError, "terminal outcome"):
            runner.check_go_output(stream(failure=TESTS[0]), "", 1, (TARGET, ASSERTION))
        with self.assertRaisesRegex(ValueError, "expected assertion"):
            runner.check_go_output(stream(failure=TARGET, diagnostic="setup failed"), "", 1, (TARGET, ASSERTION))
        with self.assertRaisesRegex(ValueError, "exit code"):
            runner.check_go_output(stream(), "", 0, (TARGET, ASSERTION))

    def test_skipped_missing_duplicate_and_extra_lifecycles_rejected(self):
        skipped = stream().splitlines()
        skipped[4] = event("skip", TESTS[0])
        exceptions = {
            "skip": "\n".join(skipped),
            "missing": stream(TESTS[:-1]),
            "duplicate": stream(TESTS + [TESTS[0]]),
            "extra": stream(TESTS + ["TestOther"]),
            "unstarted": stream().replace(event("run", TESTS[0]) + "\n", ""),
            "subtest": stream(TESTS + [f"{TESTS[0]}/extra"]),
        }
        for name, raw in exceptions.items():
            with self.subTest(name=name), self.assertRaises(ValueError):
                runner.check_go_output(raw, "", 0)

    def test_failed_compilation_timeout_stderr_and_partial_output_rejected(self):
        control = stream(failure=TARGET)
        raw_compile_failure = event("build-fail")
        attempts = [
            (raw_compile_failure, "", 1),
            (control, "", 124),
            (control, "panic: test timed out", 1),
            (control[:control.rfind("\n", 0, -1)], "", 1),
            (control.replace(event("output", output="FAIL\n") + "\n", ""), "", 1),
            (control + event("start"), "", 1),
            (control.replace(PACKAGE, "wrong/module"), "", 1),
        ]
        for raw, stderr, code in attempts:
            with self.subTest(code=code, stderr=stderr, length=len(raw)), self.assertRaises(ValueError):
                runner.check_go_output(raw, stderr, code, (TARGET, ASSERTION))

    def test_assertion_must_be_attributed_to_target(self):
        wrong = stream(failure=TARGET, diagnostic="unrelated assertion")
        start = event("output", TESTS[0], f"=== RUN   {TESTS[0]}\n")
        misplaced = event("output", TESTS[0], f"    native_test.go:197: {ASSERTION}\n")
        with self.assertRaisesRegex(ValueError, "expected assertion"):
            runner.check_go_output(wrong.replace(start, f"{start}\n{misplaced}"), "", 1, (TARGET, ASSERTION))


class ArchiveTests(unittest.TestCase):
    ROOT = "github.com/cometbft/cometbft@v0.40.1/"

    def test_verify_and_extract_only_pinned_regular_files(self):
        with tempfile.TemporaryDirectory() as temp:
            temporary = Path(temp)
            archive = temporary / "module.zip"
            with zipfile.ZipFile(archive, "w") as zipped:
                zipped.writestr(self.ROOT + "state/input.go", "contents")
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                runner.extract_source(archive, temporary / "bad", "a" * 64)
            runner.extract_source(archive, temporary / "source", runner.sha256(archive))
            self.assertEqual((temporary / "source/state/input.go").read_text(), "contents")
            self.assertFalse((temporary / "bad").exists())

    def test_rejects_traversal_wrong_prefix_and_symbolic_links(self):
        link = zipfile.ZipInfo(self.ROOT + "state/link")
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        with tempfile.TemporaryDirectory() as temp:
            temporary = Path(temp)
            for i, name in enumerate((self.ROOT + "../escaped", "foreign/blob", link)):
                archive = temporary / f"{i}.zip"
                with zipfile.ZipFile(archive, "w") as zipped:
                    zipped.writestr(name, "contents")
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, "unsafe archive entry"):
                    runner.extract_source(archive, temporary / f"source-{i}", runner.sha256(archive))
            self.assertFalse((temporary / "escaped").exists())



class SpecSnapshotTests(unittest.TestCase):
    def test_identifies_profile_commit_and_verifies_exact_spec_bytes(self):
        original = Path(__file__).resolve().parents[4] / "packages/protocol/docs/etna/SPEC.md"
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            package = root / "packages/formal/etna/native_comet"
            package.mkdir(parents=True)
            inputs = root / "inputs"
            inputs.mkdir()
            document = root / "packages/protocol/docs/etna/SPEC.md"
            document.parent.mkdir(parents=True)
            document.write_bytes(original.read_bytes())
            profile = {
                "source_commit": "b" * 40,
                "spec_path": "packages/protocol/docs/etna/SPEC.md",
                "spec_sha256": "0d7557ac484ac267c987c1b2ea2ff975653c97c1c9af926edd59b541a50c9c8e",
            }
            (package.parent / "source.json").write_text(json.dumps(profile))
            snapshot = runner.snapshot_spec(package, inputs)
            self.assertEqual(snapshot, {"profile_source_commit": "b" * 40, "sha256": profile["spec_sha256"]})
            document.write_text("different specification")
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                runner.snapshot_spec(package, inputs)


if __name__ == "__main__":
    unittest.main()
