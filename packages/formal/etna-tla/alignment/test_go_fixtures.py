"""The Go overlays compile only inside their respective temporary modules."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import rejoin
from check import HERE


class GoFixtureTests(unittest.TestCase):
    def test_cold_restart_stages_the_launcher_probe_without_replacing_upstream_tests(self):
        from persistence import stage_fixtures

        names = {"persistence_test.go", "promotion_test.go", "launch_test.go"}
        with TemporaryDirectory() as tmp:
            work = Path(tmp)
            stage_fixtures(work)
            self.assertEqual({p.name for p in work.iterdir()}, names)
            for name in names:
                self.assertEqual((work / name).read_bytes(), (HERE / "testdata" / name).read_bytes())
        for name in names:
            with self.subTest(name=name), TemporaryDirectory() as tmp:
                work = Path(tmp)
                (work / name).write_text("upstream")
                with self.assertRaisesRegex(SystemExit, name):
                    stage_fixtures(work)
                self.assertEqual(list(work.iterdir()), [work / name])
                self.assertEqual((work / name).read_text(), "upstream")

    def test_signing_service_stages_only_its_own_fixture(self):
        from persistence import stage_fixtures

        name = "key_retry_test.go"
        with TemporaryDirectory() as tmp:
            work = Path(tmp)
            stage_fixtures(work, (name,))
            self.assertEqual(list(work.iterdir()), [work / name])
            self.assertEqual((work / name).read_bytes(), (HERE / "testdata" / name).read_bytes())
            (work / name).write_text("upstream")
            with self.assertRaisesRegex(SystemExit, name):
                stage_fixtures(work, (name,))
            self.assertEqual((work / name).read_text(), "upstream")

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
