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

    def test_copies_in_inline_modules_impls_and_functions_are_reported(self):
        source = (
            "mod limits {\n    pub const MAX_BASE_FEE: u64 = 1;\n}\n"
            "impl Stub {\n    const MIN_BASE_FEE: u64 = 1;\n}\n"
            "fn f() {\n    const BLOCK_TIME_TARGET: u64 = 2;\n}\n"
        )
        crates = {"driver": self.crate("driver", source)}
        self.assertEqual([c[0] for c in copies(crates)], ["MAX_BASE_FEE", "MIN_BASE_FEE", "BLOCK_TIME_TARGET"])

    def test_comments_and_string_literals_are_not_code(self):
        source = (
            'pub const EXAMPLE: &str = r#"\nconst MAX_BASE_FEE: u64 = 1;\n"#;\n'
            'pub const QUOTED: &str = "\\"\nconst MIN_BASE_FEE: u64 = 1;\n";\n'
            "/* outer /* nested */\nconst BLOCK_TIME_TARGET: u64 = 2;\n*/\n"
            "/// const MAX_ANCHOR_OFFSET: u64 = 128;\n"
            "// const MIN_BLOCK_GAS_LIMIT: u64 = 1;\n"
        )
        crates = {"driver": self.crate("driver", source)}
        self.assertEqual(copies(crates), [])

    def test_char_literals_and_lifetimes_do_not_hide_code(self):
        source = "fn f<'a>(s: &'a str) -> bool {\n    s.contains('\"')\n}\nconst MAX_BASE_FEE: u64 = 1;\n"
        crates = {"driver": self.crate("driver", source)}
        self.assertEqual([c[0] for c in copies(crates)], ["MAX_BASE_FEE"])


if __name__ == "__main__":
    unittest.main()
