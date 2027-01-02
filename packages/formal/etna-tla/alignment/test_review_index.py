"""Keep the review index tied to runnable scenarios and the source under test."""

import re
import runpy
import unittest

from check import HERE, REVISION
from sensitivity import SUITES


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

    def test_coverage_summary_follows_the_behavior_rows(self):
        summary = (ROOT / "COVERAGE.md").read_text()
        areas = [line.split("|")[1:-1] for line in summary.splitlines() if line.startswith("| §")]
        self.assertTrue(areas)
        for area, model, code, evidence, gap in areas:
            with self.subTest(area=area.strip()):
                self.assertIn(int(model), range(4))
                self.assertIn(int(code), range(4))
                self.assertTrue(gap.strip())
                paths = re.findall(r"\]\(([^)]+)\)", evidence)
                self.assertTrue(paths)
                for path in paths:
                    self.assertTrue((ROOT / path).is_file(), path)
        self.assertEqual(len(areas), len({row[0].strip() for row in areas}))
        for label, column in (("Model", 1), ("Code", 2)):
            scores = [int(row[column]) for row in areas]
            rows = [[field.strip() for field in line.split("|")[1:-1]]
                    for line in summary.splitlines() if line.startswith(f"| {label} ")]
            n = len(scores)
            self.assertEqual(rows, [[label, f"{sum(scores)}/{3*n}",
                                     f"{sum(x >= 2 for x in scores)}/{n}", f"{scores.count(3)}/{n}"]])

    def test_rule_table_names_each_projection_and_its_expected_invariant(self):
        summary = (ROOT / "COVERAGE.md").read_text()
        rows = re.findall(r"^\|\s*(\w+Trace)\s*\|\s*(\d+)\s*\|[^|]+\|\s*`(\w+)`\s*\|$",
                          summary, re.MULTILINE)
        self.assertCountEqual(rows, [(name, str(len(changes)), invariant)
                                    for name, (_, invariant, changes) in SUITES.items()])

    def test_review_links_use_the_comparison_revision(self):
        for document in ("README.md", "COVERAGE.md", "TLA.md"):
            with self.subTest(document=document):
                # The linked Lean examples live on a separate branch.
                text = (ROOT / document).read_text()
                pins = re.findall(
                    r"github\.com/taikoxyz/taiko-mono/(?:commit|blob)/([a-f0-9]{40})\b(?!/packages/formal/etna/)",
                    text,
                )
                self.assertEqual(set(pins), {REVISION})
                labels = re.findall(
                    r"\[[^\]\n]*`([a-f0-9]{7,40})`[^\]\n]*\]\("
                    rf"https://github\.com/taikoxyz/taiko-mono/(?:blob|commit)/{REVISION}\b",
                    text,
                )
                for short in labels:
                    self.assertTrue(REVISION.startswith(short), f"Stale revision label {short}")
