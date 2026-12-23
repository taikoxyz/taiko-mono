import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
REVISION = json.loads((ROOT / "crates/test-harness/contracts/genesis.manifest.json").read_text())["revision"]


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

        dependency = r'^alethia-reth-(?:chainspec|consensus|primitives) = \{.*\brev = "([0-9a-f]{40})"'
        self.assertEqual(pins("Cargo.toml", dependency, 3), {REVISION})
        locked = r'^source = "git\+https://github\.com/taikoxyz/alethia-reth\?rev=([0-9a-f]{40})#\1"$'
        self.assertEqual(pins("Cargo.lock", locked, 3), {REVISION})
        self.assertEqual(pin("script/gen_test_harness_artifacts.sh", r'^revision = "([0-9a-f]{40})"$'), REVISION)
        # The workflow checks the revision label of the image it runs.
        image = pin("../../.github/workflows/taiko-client-rs--test.yml", r"^ +ALETHIA_RETH_IMAGE: (\S+@sha256:[0-9a-f]{64})$")
        self.assertEqual(pin("tests/entrypoint.sh", r"ALETHIA_RETH_IMAGE:-(\S+)}$"), image)
        self.assertEqual(pin("crates/test-harness/src/boot.rs", r'RETH_IMAGE: &str =\s+"([^"]+)";$'), image)




if __name__ == "__main__":
    unittest.main()
