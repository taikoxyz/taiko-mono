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

    def test_copied_shared_constant_is_reported(self):
        crates = {
            "alethia-reth-primitives": self.crate("up", "pub const SHASTA_EXTRA_DATA_LEN: usize = 7;\n"),
            "whitelist-preconfirmation-driver": self.crate("wpd", "const SHASTA_EXTRA_DATA_LEN: usize = 7;\n"),
        }
        self.assertEqual(list(duplicates(crates)), ["SHASTA_EXTRA_DATA_LEN"])

    def test_constant_exported_by_the_protocol_crate_is_reported(self):
        crates = {
            "protocol": self.crate("protocol", "pub const MAX_BLOCKS: u64 = 1;\n"),
            "driver": self.crate("driver", "pub(crate) const MAX_BLOCKS: u64 = 1;\n"),
        }
        self.assertEqual(list(duplicates(crates)), ["MAX_BLOCKS"])

    def test_private_constants_of_other_crates_may_share_a_name(self):
        crates = {
            "driver": self.crate("driver", "const RETRIES: u32 = 3;\n"),
            "proposer": self.crate("proposer", "pub const RETRIES: u32 = 5;\n"),
            "protocol": self.crate("protocol", "pub(crate) const RETRIES: u32 = 7;\n"),
        }
        self.assertEqual(duplicates(crates), {})

    def test_associated_and_same_crate_constants_are_ignored(self):
        crates = {
            "protocol": self.crate("protocol", "impl Stub {\n    pub const SECONDS_PER_SLOT: u64 = 12;\n}\n"),
            "alethia-reth-primitives": self.crate("up", "pub const X: u8 = 1;\nmod m {\nconst X: u8 = 1;\n}\n"),
        }
        self.assertEqual(duplicates(crates), {})


if __name__ == "__main__":
    unittest.main()
