#!/usr/bin/env python3
"""Tests for check_duplicate_consts.py."""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from check_duplicate_consts import duplicates  # noqa: E402


class DuplicateConstsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def crate(self, name, source):
        src = os.path.join(self.tmp.name, name, "src")
        os.makedirs(src)
        with open(os.path.join(src, "lib.rs"), "w") as f:
            f.write(source)
        return src

    def test_copied_upstream_constant_is_reported(self):
        crates = {
            "alethia-reth-primitives": self.crate("up", "pub const SHASTA_EXTRA_DATA_LEN: usize = 7;\n"),
            "whitelist-preconfirmation-driver": self.crate("wpd", "const SHASTA_EXTRA_DATA_LEN: usize = 7;\n"),
        }
        self.assertEqual(list(duplicates(crates)), ["SHASTA_EXTRA_DATA_LEN"])

    def test_import_and_restricted_visibility(self):
        crates = {
            "a": self.crate("a", "pub(crate) const LIMIT: u64 = 1;\nuse b::OTHER;\n"),
            "b": self.crate("b", "pub const OTHER: u64 = 2;\n"),
        }
        self.assertEqual(duplicates(crates), {})
        crates["c"] = self.crate("c", "pub(crate) const LIMIT: u64 = 1;\n")
        self.assertEqual(list(duplicates(crates)), ["LIMIT"])

    def test_associated_and_same_crate_constants_are_ignored(self):
        crates = {
            "a": self.crate("a", "impl Stub {\n    pub const SECONDS_PER_SLOT: u64 = 12;\n}\n"),
            "b": self.crate("b", "const SECONDS_PER_SLOT: u64 = 12;\nmod x {\nconst SECONDS_PER_SLOT: u64 = 12;\n}\n"),
        }
        self.assertEqual(duplicates(crates), {})


if __name__ == "__main__":
    unittest.main()
