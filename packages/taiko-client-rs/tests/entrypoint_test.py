"""Exercise the real entrypoint with disposable Cargo, Docker and helper-build executables."""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = (ROOT / "tests/entrypoint.sh").read_text()
DEFAULT_EL_IMAGE = re.search(r"^default_el_image=(\S+)$", SCRIPT, re.M).group(1)
PULLED = {"ghcr.io/foundry-rs/foundry:v1.5.1", "ghcr.io/foundry-rs/foundry:v1.8.5"}
LOG = "import json, os, pathlib, sys, time\n" \
      "with open(os.environ['CALLS'], 'a') as f: f.write(json.dumps([{name!r}] + sys.argv[1:]) + '\\n')\n"


class Entrypoint(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for name in ("tests", "script", "bin"):
            (self.root / name).mkdir()
        shutil.copy(ROOT / "tests/entrypoint.sh", self.root / "tests")
        self.log = self.root / "calls"
        self.env = dict(os.environ, PATH=f"{self.root / 'bin'}:{os.environ['PATH']}",
                        CALLS=str(self.log), TAIKO_CLIENT_RS_TEST_RUN="fixture-run")
        for key in ("ALETHIA_RETH_IMAGE", "ANVIL_IMAGE", "LANDER_ANVIL_IMAGE", "PULL_POLICY", "TAIKO_CLIENT_RS_TEST_LANE"):
            self.env.pop(key, None)
        self.executable("bin/cargo", LOG.format(name="cargo") + '''
if os.environ.get('WAIT'):
    pathlib.Path(os.environ['WAIT']).touch()
    time.sleep(60)
sys.exit(int(os.environ.get('RUN_STATUS', '0')))
''')
        self.executable("bin/docker", LOG.format(name="docker") + '''
if sys.argv[1] == 'info' and os.environ.get('NO_DOCKER'): sys.exit(1)
if sys.argv[1:3] == ['image', 'inspect'] and os.environ.get('NO_LOCAL_IMAGES'): sys.exit(1)
if sys.argv[1] == 'ps': print('owned-container')
if sys.argv[1:3] == ['network', 'ls']: print('owned-network')
''')
        for name in ("comet", "execution_runtime"):
            self.executable(f"bin/build_{name}", LOG.format(name=f"build_{name}"))
            (self.root / f"script/build_{name}.sh").write_text(f'exec build_{name} "$@"\n')

    def executable(self, name, contents):
        path = self.root / name
        path.write_text("#!/usr/bin/env python3\n" + contents)
        path.chmod(0o755)

    def run_entrypoint(self, *args, status=0):
        self.log.unlink(missing_ok=True)
        result = subprocess.run(["bash", str(self.root / "tests/entrypoint.sh"), *args],
                                env=self.env, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, status, result.stderr)
        return self.calls()

    def calls(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    @staticmethod
    def builds(calls):
        return [row for row in calls if row[0].startswith("build_")]

    @staticmethod
    def pulls(calls):
        return {row[3] for row in calls if row[:3] == ["docker", "pull", "--quiet"]}

    def test_prepares_everything_then_runs_with_the_callers_arguments(self):
        args = ["--no-capture", "-E", "test(a) | test(b)", "--retries", "1", "--", "--exact", "--skip", "other"]
        self.env["RUN_STATUS"] = "4"
        calls = self.run_entrypoint(*args, status=4)
        self.assertEqual(self.pulls(calls), PULLED)
        self.assertEqual(self.builds(calls), [["build_comet"]])
        runs = [row for row in calls if row[0] == "cargo"]
        self.assertEqual(len(runs), 1, calls)
        self.assertEqual(runs[0][:3], ["cargo", "nextest", "run"])
        self.assertEqual(runs[0][-len(args):], args)
        self.assertGreater(calls.index(runs[0]), calls.index(["build_comet"]))

    def test_missing_default_el_image_is_built_and_never_pulled(self):
        self.env["NO_LOCAL_IMAGES"] = "1"
        calls = self.run_entrypoint()
        self.assertIn(["build_execution_runtime", DEFAULT_EL_IMAGE], calls)
        self.assertEqual(self.pulls(calls), PULLED)

    def test_image_overrides_and_pull_policy(self):
        overrides = {"ANVIL_IMAGE": "own:anvil", "LANDER_ANVIL_IMAGE": "own:lander-anvil",
                     "ALETHIA_RETH_IMAGE": "own:reth"}
        self.env.update(overrides)
        self.assertEqual(self.pulls(self.run_entrypoint()), set(overrides.values()))
        self.env["PULL_POLICY"] = "missing"
        self.assertEqual(self.pulls(self.run_entrypoint()), set())
        self.env["NO_LOCAL_IMAGES"] = "1"
        calls = self.run_entrypoint()
        self.assertEqual(self.pulls(calls), set(overrides.values()))
        self.assertNotIn("build_execution_runtime", [row[0] for row in calls])

    def test_tiers_and_lanes_select_their_filter(self):
        def selected(*args):
            run = next(row for row in self.run_entrypoint(*args) if row[0] == "cargo")
            return run[run.index("-E") + 1]

        native = "(binary_id(taiko-client::governance_recovery) | binary_id(abci::staking))"
        for tier, base in (((), "kind(test) & !test(=stale_l1_finality_pauses_and_resumes_l2)"),
                           (("--full",), "kind(test)")):
            # The lane term must bind to the whole tier filter, whatever operators the tier uses.
            for lane, expected in (("", base), ("native", f"({base}) & {native}"), ("devnet", f"({base}) & !{native}")):
                with self.subTest(tier=tier, lane=lane):
                    self.env["TAIKO_CLIENT_RS_TEST_LANE"] = lane
                    self.assertEqual(selected(*tier), expected)
        self.env["TAIKO_CLIENT_RS_TEST_LANE"] = "shard1"
        self.assertEqual(self.run_entrypoint(status=2), [])

    def test_filters_name_existing_tests_and_binaries(self):
        sources = [path.read_text() for path in ROOT.glob("crates/*/tests/*.rs")]
        for name in re.findall(r"test\(=(\w+)\)", SCRIPT):
            self.assertTrue(any(re.search(rf"^async fn {name}\(", source, re.M) for source in sources), name)
        for path in ("bin/client/tests/governance_recovery.rs", "crates/abci/tests/staking.rs"):
            self.assertTrue((ROOT / path).is_file(), path)

    def test_help_and_no_run_need_no_docker(self):
        for argument in ("--help", "-h", "--no-run"):
            with self.subTest(argument=argument):
                self.assertEqual([row[0] for row in self.run_entrypoint(argument)], ["cargo"])

    def test_unreachable_docker_fails_before_any_preparation(self):
        self.env["NO_DOCKER"] = "1"
        self.assertEqual(self.run_entrypoint(status=1), [["docker", "info"]])

    def test_sigterm_forwards_and_cleans_only_its_run(self):
        ready = self.root / "ready"
        self.env["WAIT"] = str(ready)
        with subprocess.Popen(["bash", str(self.root / "tests/entrypoint.sh")], env=self.env,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as child:
            deadline = time.monotonic() + 10
            while not ready.exists() and child.poll() is None and time.monotonic() < deadline:
                time.sleep(.01)
            self.assertTrue(ready.exists(), "entrypoint never reached the scenarios")
            child.send_signal(signal.SIGTERM)
            self.assertEqual(child.wait(timeout=3), 143)
        for row in (["docker", "ps", "-aq", "--filter", "label=taiko-client-rs.test-run=fixture-run"],
                    ["docker", "network", "ls", "-q", "--filter", "label=taiko-client-rs.test-run=fixture-run"],
                    ["docker", "rm", "-f", "-v", "owned-container"], ["docker", "network", "rm", "owned-network"]):
            self.assertIn(row, self.calls())


if __name__ == "__main__":
    unittest.main()
