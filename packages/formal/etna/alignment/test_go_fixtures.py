"""The Go overlays compile only inside their respective temporary modules."""

import unittest

import rejoin
from check import HERE


class GoFixtureTests(unittest.TestCase):
    def test_overlays_stay_out_of_root_go_package_discovery(self):
        # Go skips testdata when expanding ./... from the repository root.
        for directory in (HERE, HERE.parent / "comet"):
            with self.subTest(directory=directory.name):
                overlays = set(directory.rglob("*.go"))
                self.assertTrue(overlays)
                self.assertEqual(overlays, set((directory / "testdata").glob("*.go")))
        tracked = {p for p in rejoin.sources() if p.suffix == ".go"}
        self.assertEqual(tracked, {HERE / "testdata" / name
                                   for name in ("pending_vote.go", "pending_vote_test.go")})
