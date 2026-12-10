#!/usr/bin/env python3
"""Tests for check_duplicate_consts.py."""
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from check_duplicate_consts import copies  # noqa: E402


class CopiesTest(unittest.TestCase):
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
        crates = {"whitelist-preconfirmation-driver": self.crate("wpd", "const SHASTA_EXTRA_DATA_LEN: usize = 7;\n")}
        self.assertEqual([c[0] for c in copies(crates)], ["SHASTA_EXTRA_DATA_LEN"])

    def test_owner_may_define_and_others_may_not(self):
        crates = {
            "protocol": self.crate("protocol", "pub const MAX_ANCHOR_OFFSET: u64 = 128;\n"),
            "driver": self.crate("driver", "pub(crate) const MAX_ANCHOR_OFFSET: u64 = 128;\n"),
        }
        self.assertEqual([(c[0], c[2]) for c in copies(crates)], [("MAX_ANCHOR_OFFSET", "driver")])

    def test_unlisted_constants_are_not_checked(self):
        crates = {
            "protocol": self.crate("protocol", "mod private {\npub const RETRIES: u32 = 7;\n}\n"),
            "driver": self.crate("driver", "const RETRIES: u32 = 3;\n"),
            "proposer": self.crate("proposer", "pub const RETRIES: u32 = 5;\n"),
        }
        self.assertEqual(copies(crates), [])

    def test_associated_constants_are_ignored(self):
        crates = {"driver": self.crate("driver", "impl Stub {\n    pub const MAX_BASE_FEE: u64 = 1;\n}\n")}
        self.assertEqual(copies(crates), [])


if __name__ == "__main__":
    unittest.main()
