"""Check the evidence gate without invoking Foundry."""

import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location("inbox_run", Path(__file__).with_name("run.py"))
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)


class GateTests(unittest.TestCase):
    def results(self):
        return {name: {"status": "Success", "reason": None} for name in runner.CASES}

    def test_complete_inventory(self):
        envelope = {runner.SUITE: {"test_results": self.results()}}
        self.assertEqual(runner.check_results(json.dumps(envelope), 0), sorted(runner.CASES))

    def test_incomplete_or_failed_evidence(self):
        results = self.results()
        first = next(iter(results))
        bad = [
            ({}, 0),
            ({first: results[first]}, 0),
            ({**results, "testUnexpected()": results[first]}, 0),
            ({**results, first: {"status": "Skipped"}}, 0),
            ({**results, first: {"status": "Failure"}}, 0),
            ({**results, first: {"status": "Success", "reason": "setup error"}}, 0),
            (results, 1),
            (results, 124),
        ]
        for cases, code in bad:
            with self.subTest(cases=cases, code=code), self.assertRaises(ValueError):
                runner.check_results(json.dumps({runner.SUITE: {"test_results": cases}}), code)
        with self.assertRaises(ValueError):
            runner.check_results('{"errors": ["compiler error"]}', 0)
        with self.assertRaises(ValueError):
            runner.check_results('{"x": 1,"x": 2}', 0)

    def test_drift_refused_before_copy(self):
        with tempfile.TemporaryDirectory() as temp:
            src = Path(temp) / "fixture.sol"
            dest = Path(temp) / "snapshot.sol"
            src.write_bytes(b"expected")
            digest = runner.digest(src)
            src.write_bytes(b"different")
            with self.assertRaisesRegex(ValueError, "digest"):
                runner.copy_checked(src, dest, digest)
            self.assertFalse(dest.exists())


if __name__ == "__main__":
    unittest.main()
