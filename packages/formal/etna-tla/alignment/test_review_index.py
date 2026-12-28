"""Keep the review index tied to runnable scenarios and the source under test."""

import re
import runpy
import unittest

from check import HERE, REVISION


ROOT = HERE.parent


class ReviewIndexTest(unittest.TestCase):
    def test_each_config_has_a_runner_and_registered_targets_in_the_index(self):
        registered = runpy.run_path(str(ROOT / "check.py"))["WITNESSES"]
        self.assertCountEqual((cfg.stem for cfg in ROOT.glob("*.cfg")), registered.keys())
        rows = re.findall(
            r"^\|\s*\[(\w+)\]\((\w+)\.cfg\)\s*\|(.+)$",
            (ROOT / "TLA.md").read_text(),
            re.MULTILINE,
        )
        self.assertCountEqual((name for name, _, _ in rows), registered.keys())
        for name, config, cells in rows:
            with self.subTest(scenario=name):
                self.assertEqual(name, config)
                self.assertTrue((ROOT / f"{name}.cfg").is_file())
                examples = re.findall(r"`(No\w+)`", cells)
                self.assertTrue(examples)
                self.assertLessEqual(set(examples), set(registered[name]))
                scripts = re.findall(r"\]\(((?:alignment|comet)/\w+\.py)\)", cells)
                self.assertTrue(scripts)
                for script in scripts:
                    self.assertTrue((ROOT / script).is_file(), script)

    def test_review_links_use_the_comparison_revision(self):
        for document in ("README.md", "COVERAGE.md", "TLA.md"):
            with self.subTest(document=document):
                # The linked Lean examples live on a separate branch.
                pins = re.findall(
                    r"github\.com/taikoxyz/taiko-mono/(?:commit|blob)/([a-f0-9]{40})\b(?!/packages/formal/etna/)",
                    (ROOT / document).read_text(),
                )
                self.assertEqual(set(pins), {REVISION})
