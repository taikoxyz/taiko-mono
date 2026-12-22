"""Keep the alethia-reth and CometBFT pins in agreement, and exercise script/build_execution_runtime.sh with a
disposable Docker executable."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
# Built locally by tests/entrypoint.sh from the Dockerfile's execution-runtime target.
REVISION = re.search(r"^default_el_image=alethia-reth:etna-([0-9a-f]{40})$",
                     (ROOT / "tests/entrypoint.sh").read_text(), re.M).group(1)
PINNED = f"alethia-reth:etna-{REVISION}"


class AlethiaPins(unittest.TestCase):
    def test_alethia_pins_agree(self):
        def pin(path, pattern):
            match = re.search(pattern, (ROOT / path).read_text(), re.M)
            self.assertIsNotNone(match, f"{path} no longer matches {pattern}")
            return match.group(1)

        def pins(path, pattern, count):
            found = re.findall(pattern, (ROOT / path).read_text(), re.M)
            self.assertEqual(len(found), count, f"{path}: {pattern} matched {found}")
            return set(found)

        dockerfile = (ROOT / "Dockerfile").read_text()
        first = next(line for line in dockerfile.splitlines() if line and not line.startswith("#"))
        self.assertEqual(first, "ARG ALETHIA_RETH_IMAGE=execution-source")
        source_build = " ".join(dict(dockerfile_stages(ROOT / "Dockerfile"))["execution-build"])
        self.assertEqual(set(re.findall(r"\b[0-9a-f]{40}\b", source_build)), {REVISION})
        self.assertEqual(pin("crates/test-harness/src/boot.rs", r'^pub\(crate\) const RETH_IMAGE: &str = "([^"]+)";$'), PINNED)
        dependency = r'^alethia-reth-(?:chainspec|consensus|primitives) = \{.*\brev = "([0-9a-f]{40})"'
        self.assertEqual(pins("Cargo.toml", dependency, 3), {REVISION})
        self.assertEqual(pins("tools/etna-el-import/Cargo.toml", dependency, 2), {REVISION})
        locked = r'^source = "git\+https://github\.com/taikoxyz/alethia-reth\?rev=([0-9a-f]{40})#\1"$'
        self.assertEqual(pins("Cargo.lock", locked, 3), {REVISION})
        self.assertEqual(pins("tools/etna-el-import/Cargo.lock", locked, 2), {REVISION})
        dataset = "tools/etna-el-import/src/dataset.rs"
        self.assertEqual(pin(dataset, r'^const ALETHIA_REVISION: &str = "([0-9a-f]{40})";$'), REVISION)
        reth = r'^source = "git\+https://github\.com/ethereum-optimism/reth\?tag=[^#"]+#([0-9a-f]{40})"$'
        self.assertEqual({pin(dataset, r'^const RETH_REVISION: &str = "([0-9a-f]{40})";$')},
                         set(re.findall(reth, (ROOT / "tools/etna-el-import/Cargo.lock").read_text(), re.M)))
        self.assertEqual(pin("script/gen_test_harness_artifacts.sh", r'^revision = "([0-9a-f]{40})"$'), REVISION)
        manifest = json.loads((ROOT / "crates/test-harness/contracts/genesis.manifest.json").read_text())
        self.assertEqual(manifest["revision"], REVISION)
        # The tests run the image that ships; each workflow checks its revision label.
        image = r"^ +ALETHIA_RETH_IMAGE: (\S+@sha256:[0-9a-f]{64})$"
        workflows = "../../.github/workflows/taiko-client-rs--"
        self.assertEqual(pin(f"{workflows}test.yml", image), pin(f"{workflows}docker.yml", image))


class CometPin(unittest.TestCase):
    def test_the_image_holds_the_executable_the_manifest_pins(self):
        manifest = json.loads((ROOT / "comet-manifest.json").read_text())
        pinned = manifest["platforms"]["linux/amd64"]
        dockerfile = (ROOT / "Dockerfile").read_text()
        self.assertIn(f"cometbft/cometbft:v0.40.1@{pinned['artifact']['platform_manifest']} AS comet-amd64", dockerfile)
        self.assertIn(f'echo "{pinned["sha256"]}  /usr/bin/cometbft" | sha256sum -c -', dockerfile)
        self.assertIn(manifest["source_commit"], dockerfile)


def dockerfile_stages(path):
    """[(stage name or None, instructions)] with continuation lines joined; comments and blank lines dropped."""
    stages, parts = [], []
    for line in path.read_text().splitlines():
        if not parts and (not line.strip() or line.lstrip().startswith("#")):
            continue
        parts.append(line.removesuffix("\\").strip())
        if line.endswith("\\"):
            continue
        instruction, parts = " ".join(parts), []
        if instruction.startswith("FROM "):
            words = instruction.split()
            stages.append((words[3] if len(words) == 4 and words[2].upper() == "AS" else None, [instruction]))
        elif stages:
            stages[-1][1].append(instruction)
    return stages


class ExecutionRuntime(unittest.TestCase):
    def test_builds_only_the_execution_stage_from_worktree_bytes(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            package = root / "packages/taiko-client-rs"
            (package / "script").mkdir(parents=True)
            shutil.copy(ROOT / "script/build_execution_runtime.sh", package / "script")
            (package / "Dockerfile").write_text("committed\n")
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            subprocess.run(["git", "add", "-A"], cwd=root, check=True)
            (package / "Dockerfile").write_text("uncommitted\n")
            (root / "bin").mkdir()
            docker = root / "bin/docker"
            docker.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
if sys.argv[1] == 'info':
    print(os.environ['DOCKER_ARCH'])
else:
    dockerfile = pathlib.Path(sys.argv[sys.argv.index('-f') + 1])
    assert dockerfile == pathlib.Path(sys.argv[-1]) / 'packages/taiko-client-rs/Dockerfile'
    pathlib.Path(os.environ['CALL']).write_text(json.dumps([dockerfile.read_text()] + sys.argv[1:]))
''')
            docker.chmod(0o755)
            env = dict(os.environ, PATH=f"{root / 'bin'}:{os.environ['PATH']}", CALL=str(root / "call"))
            for machine, platform, jobs in (("x86_64", "linux/amd64", ""), ("aarch64", "linux/arm64", "4")):
                with self.subTest(machine=machine):
                    # /bin/bash is Bash 3.2 on macOS.
                    subprocess.run(["/bin/bash", str(package / "script/build_execution_runtime.sh"), PINNED], check=True,
                                   env=dict(env, DOCKER_ARCH=machine, CARGO_BUILD_JOBS=jobs), timeout=30)
                    dockerfile, *build = json.loads((root / "call").read_text())
                    self.assertEqual(dockerfile, "uncommitted\n")
                    self.assertEqual(build[:3], ["build", "--platform", platform])
                    self.assertEqual(build[5:-1], ["--target", "execution-runtime"] +
                                     (["--build-arg", f"CARGO_BUILD_JOBS={jobs}"] if jobs else []) + ["-t", PINNED])


if __name__ == "__main__":
    unittest.main()
