"""Exercise the offline comparison against a temporary commit history."""

import io
import os
import subprocess
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from drift import compare


class DriftTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        # In particular, do not inherit the caller's Git index or work tree.
        env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        clean = patch.dict(os.environ, env, clear=True)
        clean.start()
        self.addCleanup(clean.stop)
        self.git("init", "-q")
        self.spec = "packages/protocol/docs/etna/SPEC.md"
        self.pin = self.commit(self.spec)

    def git(self, *args):
        return subprocess.check_output(
            ["git", "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
             "-c", "core.hooksPath=disabled-hooks", *args], cwd=self.root, text=True, timeout=10,
        ).strip()

    def commit(self, *paths):
        for path in paths:
            dest = self.root / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text("fixture\n")
        self.git("add", "-A")
        self.git("commit", "--no-gpg-sign", "-qm", "fixture")
        return self.git("rev-parse", "HEAD")

    def check(self, code, target="HEAD"):
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(out):
            self.assertEqual(compare(target, root=self.root, pin=self.pin), code)
        return out.getvalue()

    def test_unchanged_inputs(self):
        self.assertIn("ahead 0, behind 0", self.check(0))
        head = self.commit("pnpm-lock.yaml", "packages/formal/etna-tla/Signer.tla")
        (self.root / self.spec).write_text("uncommitted")
        report = self.check(0)
        self.assertIn(self.pin, report)
        self.assertIn(head, report)
        self.assertIn("ahead 1, behind 0", report)

    def test_changed_inputs_and_rename_out_of_scope(self):
        (self.root / self.spec).rename(self.root / "moved.md")
        paths = ("packages/protocol/contracts/Inbox.sol", "packages/protocol/test/check.sol",
                 "packages/protocol/.tool-versions",
                 "packages/protocol/foundry.toml", "packages/protocol/package.json",
                 "packages/taiko-client-rs/Cargo.lock", "packages/taiko-client-rs/tools/etna-comet/go.mod",
                 "testdata/etna_vectors/vectors.json")
        self.commit(*paths)
        report = self.check(1)
        for path in (*paths, self.spec):
            self.assertIn(path, report.splitlines())

    def test_importer_depends_on_both_root_go_files(self):
        for name in ("go.mod", "go.sum"):
            with self.subTest(name=name):
                head = self.commit(name)
                self.assertEqual(self.check(1).splitlines()[-1], name)
                self.pin = head

    def test_incomplete_or_unrelated_history(self):
        self.assertIn("comparison failed", self.check(2, "missing-branch"))
        base = self.pin
        self.pin = self.commit("other")
        self.assertIn("ahead 0, behind 1", self.check(2, base))
        self.git("checkout", "-q", "--detach", base)
        self.commit("parallel")
        self.assertIn("ahead 1, behind 1", self.check(2))


if __name__ == "__main__":
    unittest.main()
