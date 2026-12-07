"""Regression tests for the alloc-only Etna genesis builder (stdlib only)."""
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PROTOCOL = Path(__file__).resolve().parents[3]
SCRIPT = PROTOCOL / "script/layer2/build_etna_genesis.py"
FIXTURE = Path(__file__).resolve().parent / "etna_genesis_fixture.py"


def _module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class EtnaGenesisBuilderTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.builder = _module("etna_genesis", SCRIPT)
        cls.fixture = _module("etna_genesis_fixture", FIXTURE)

    def setUp(self):
        self.base = {
            "config": {"chainId": 167001, "extra": {"unchanged": True}},
            "timestamp": "0x0", "extraData": "0x001122", "gasLimit": "0x1c9c380",
            "alloc": {"ABCDEF0000000000000000000000000000000000": {"balance": "123"}},
        }
        self.addresses = dict(self.fixture.ADDRESSES)
        self.predeploys = self.fixture.predeploys()
        self.l1_signal_service = self.fixture.L1_SIGNAL_SERVICE
        self.l1_inbox = self.fixture.L1_INBOX
        self.l1_taiko_token = self.fixture.L1_TAIKO_TOKEN
        self.config = self.fixture.config()

    def _build(self, predeploys=None, config=None):
        return self.builder.build(self.base, self.predeploys if predeploys is None else predeploys,
                                  self.config if config is None else config,
                                  self.l1_signal_service, l1_inbox=self.l1_inbox,
                                  l1_taiko_token=self.l1_taiko_token)

    def _assert_refused(self, diagnostic):
        """Require the build and the CLI to fail with a one-line `diagnostic` and no output."""
        with self.assertRaisesRegex(ValueError, diagnostic) as caught:
            self._build()
        self.assertNotIn("\n", str(caught.exception))
        with tempfile.TemporaryDirectory() as directory:
            result, output = self._run_cli(directory, json.dumps(self.base))
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(output.exists(), "a refused genesis must leave no output file")
            self.assertTrue(result.stderr.startswith("build_etna_genesis.py: error: "),
                            result.stderr)
            self.assertEqual(result.stderr.count("\n"), 1, result.stderr)
            self.assertRegex(result.stderr, diagnostic)

    def _etna(self, **values):
        """Set fields of the configuration's `etna` block."""
        self.config["etna"].update(values)

    def _system_account(self, code):
        return {"balance": "0x0", "nonce": "0x1", "code": code}

    def test_build_is_alloc_only_reproducible_and_zero_balance(self):
        self.base["stateRoot"] = "0x" + "aa" * 32
        before = json.loads(json.dumps([self.base, self.predeploys, self.config]))
        first = self._build()
        second = self._build()
        self.assertEqual(first, second)
        self.assertNotIn("stateRoot", first)
        self.assertEqual([self.base, self.predeploys, self.config], before,
                         "builder must not mutate input")
        before = before[0]
        self.assertEqual({k: v for k, v in first.items() if k != "alloc"},
                         {k: v for k, v in before.items() if k not in ("alloc", "stateRoot")})
        self.assertEqual(first["alloc"], {
            "0xabcdef0000000000000000000000000000000000": {"balance": "123"},
            **self.predeploys,
            "0x000f3df6d732807ef1319fb7b8bb8522d0beac02":
                self._system_account(self.builder.ROOTS_RUNTIME),
            "0x0000f90827f1c53a10cb7a02335b175320002935":
                self._system_account(self.builder.HISTORY_RUNTIME),
        })

    def test_replaces_prefixed_and_uppercase_target_allocs(self):
        roots = self.builder.ROOTS.removeprefix("0x")
        history = self.builder.HISTORY.removeprefix("0x")
        self.base["alloc"][roots.upper()] = {"balance": "99", "code": "0xffff"}
        self.base["alloc"]["0x" + history.upper()] = {"balance": "7", "nonce": "0x5"}
        alloc = self._build()["alloc"]
        self.assertNotIn(roots.upper(), alloc)
        self.assertNotIn("0x" + history.upper(), alloc)
        self.assertEqual(alloc[self.builder.ROOTS], self._system_account(self.builder.ROOTS_RUNTIME))
        self.assertEqual(alloc[self.builder.HISTORY],
                         self._system_account(self.builder.HISTORY_RUNTIME))
        self.assertEqual(len(alloc), 12)

    def test_predeploys_replace_base_accounts_at_the_same_address(self):
        anchor = self.addresses["TaikoAnchor"]
        self.base["alloc"][anchor.removeprefix("0x")] = {
            "balance": "0x1", "code": "0xdead", "storage": {"0x00": "0x01"},
        }
        alloc = self._build()["alloc"]
        self.assertEqual(alloc[anchor], self.predeploys[anchor])

    def test_rejects_a_signal_service_without_beacon_roots(self):
        # Vector 5.v.
        for value in (False, 1, "true", "0x1", None):
            self.config["usesBeaconRoots"] = value
            self._assert_refused("predeploy config: usesBeaconRoots must be true on a new Etna "
                                 "network")
        del self.config["usesBeaconRoots"]
        self._assert_refused("usesBeaconRoots must be true")

    def test_accepts_any_base_genesis_timestamp(self):
        # Vector 5.ab: no L2 contract holds the fork time.
        for value in ("0x0", "0x64", 100):
            self.base["timestamp"] = value
            self.assertEqual(self._build()["timestamp"], value)
        del self.base["timestamp"]
        self.assertNotIn("timestamp", self._build())

    def test_rejects_l1_flags_other_than_the_configuration(self):
        other = "0x00000000000000000000000000000000000000bb"
        for flag, key in (("l1_signal_service", "remoteSignalService"),
                          ("l1_inbox", "etna.inbox"), ("l1_taiko_token", "etna.l1TaikoToken")):
            with self.subTest(flag=flag):
                self.setUp()
                configured = getattr(self, flag)
                setattr(self, flag, other)
                self._assert_refused("predeploy config: " + key + " " + configured + " is not the --"
                                     + flag.replace("_", "-") + " " + other)
                setattr(self, flag, configured.upper().replace("0X", "0x"))
                self._build()
        del self.config["remoteSignalService"]
        self._assert_refused("remoteSignalService None is not the --l1-signal-service")

    def test_projects_generator_accounts_to_genesis_fields(self):
        anchor = self.addresses["TaikoAnchor"]
        implementation = self.addresses["TaikoAnchorImpl"]
        code = self.predeploys[anchor]["code"]
        owner = self.fixture.OWNER
        self.predeploys[anchor] = {
            "contractName": "TaikoAnchor", "balance": "0x0", "code": code.upper().replace("0X", "0x"),
            "storage": {"0x0": "0x1", "0x33": owner.upper().replace("0X", "0x"), "0xC9": "0x101",
                        "0x100": "0x0",
                        self.fixture.IMPLEMENTATION_SLOT: implementation.upper().replace("0X", "0x")},
        }
        account = self._build()["alloc"][anchor]
        word = self.fixture.word
        self.assertEqual(account, {
            "balance": "0x0", "code": code,
            "storage": {word(0): word(1), word(51): self.fixture.address_word(owner),
                        word(201): word(0x101), word(256): word(0),
                        self.fixture.IMPLEMENTATION_SLOT: self.fixture.address_word(implementation)},
        })

    def test_rejects_predeploy_accounts_clients_cannot_parse(self):
        anchor = self.addresses["TaikoAnchor"]
        cases = [
            ({"balance": "0x0", "code": "0x60", "secretKey": "0x01"}, "unknown fields: secretKey"),
            ({"code": "0x60"}, "has no balance"),
            ({"balance": "0x0", "code": "0x60", "storage": {"0x1": "0x1", "0x01": "0x2"}},
             "duplicate storage slot"),
            ({"balance": "0x0", "code": "0x60", "storage": {"0x" + "00" * 33: "0x1"}},
             "at most 32 bytes"),
            ({"balance": "0x0", "code": "0x60", "storage": {"0x1": 1}}, "at most 32 bytes"),
            ({"balance": "0x0", "code": "0x6"}, "code must be 0x-prefixed hex bytes"),
            ({"balance": "0x0", "code": "0x60 00"}, "code must be 0x-prefixed hex bytes"),
            ({"balance": "0x0", "code": "6000"}, "code must be 0x-prefixed hex bytes"),
            ({"balance": "0x0", "code": 96}, "code must be 0x-prefixed hex bytes"),
        ]
        for account, diagnostic in cases:
            predeploys = dict(self.predeploys)
            predeploys[anchor] = account
            with self.assertRaisesRegex(ValueError, diagnostic):
                self._build(predeploys=predeploys)

    def test_rejects_predeploys_for_another_chain(self):
        self.config["chainId"] = 167
        with self.assertRaisesRegex(ValueError, "chainId differs"):
            self._build()

    def test_rejects_normalized_predeploy_aliases(self):
        anchor = self.addresses["TaikoAnchor"]
        self.predeploys[anchor.removeprefix("0x")] = self.predeploys[anchor]
        with self.assertRaisesRegex(ValueError, "duplicate predeploy address"):
            self._build()

    def test_refuses_staking_owner_without_code_unless_devnet(self):
        # The staking owner is a DAO contract; only a devnet may give it to a key.
        owner = self.fixture.STAKING_OWNER
        self._build()
        self._etna(devnet=False)
        self._assert_refused("predeploy config: etna.stakingOwner " + owner + " holds no code in "
                             "the genesis; outside a devnet it must be")
        self.base["alloc"][owner] = {"balance": "0x0", "code": "0x"}
        self._assert_refused("etna.stakingOwner " + owner + " holds no code")
        self.base["alloc"][owner] = {"balance": "0x0", "code": "0x6000"}
        alloc = self._build()["alloc"]
        self.assertEqual(alloc[owner]["code"], "0x6000")
        del self.base["alloc"][owner]
        self.predeploys[owner] = {"balance": "0x0", "code": "0x6000"}
        self._build()

    def test_cli_rejects_duplicate_literal_alloc_keys_without_output(self):
        key = "0xabcdef0000000000000000000000000000000000"
        raw_base = ('{"config":{"chainId":167001},"alloc":{'
                    + json.dumps(key) + ':{"balance":"123"},'
                    + json.dumps(key) + ':{"balance":"456"}}}')
        self._assert_cli_rejected(raw_base)

    def test_cli_rejects_normalized_alloc_aliases_without_output(self):
        self.base["alloc"]["0xabcdef0000000000000000000000000000000000"] = {"balance": "456"}
        self._assert_cli_rejected(json.dumps(self.base),
                                  "duplicate alloc address after normalization")

    def test_cli_valid_json_preserves_output_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            result, output = self._run_cli(directory, json.dumps(self.base))
            self.assertEqual(result.returncode, 0, result.stderr)
            expected = (json.dumps(self._build(), sort_keys=True, indent=2) + "\n").encode()
            self.assertEqual(output.read_bytes(), expected)

    def test_cli_failure_prints_one_line_and_removes_old_output(self):
        self.config["usesBeaconRoots"] = False
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "genesis.json"
            output.write_text("{}")
            result, output = self._run_cli(directory, json.dumps(self.base))
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(output.exists(), "the earlier output must be gone")
            self.assertNotIn("Traceback", result.stderr)
            self.assertRegex(result.stderr.strip(), r"^build_etna_genesis.py: error: predeploy "
                             r"config: usesBeaconRoots must be true[^\n]*$")
            self.assertEqual(sorted(p.name for p in Path(directory).iterdir()),
                             ["base.json", "genesis_alloc.json", "genesis_config.json"],
                             "no temporary file left")

    def test_fixture_script_builds_through_the_cli(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "genesis.json"
            result = subprocess.run([sys.executable, str(FIXTURE), "--output", str(output)],
                                    text=True, capture_output=True, check=False)
            self.assertEqual(result.returncode, 0, result.stderr)
            alloc = json.loads(output.read_text())["alloc"]
            self.assertEqual(len(alloc), 11, "nine predeploys and two system contracts")

    def _assert_cli_rejected(self, raw_base, diagnostic="duplicate JSON key"):
        with tempfile.TemporaryDirectory() as directory:
            result, output = self._run_cli(directory, raw_base)
            self.assertFalse(output.exists(), "rejected input must not create genesis output")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(diagnostic, result.stderr)

    def _run_cli(self, directory, raw_base):
        base = Path(directory) / "base.json"
        predeploys = Path(directory) / "genesis_alloc.json"
        config = Path(directory) / "genesis_config.json"
        output = Path(directory) / "genesis.json"
        base.write_text(raw_base)
        predeploys.write_text(json.dumps(self.predeploys))
        config.write_text(json.dumps(self.config))
        result = subprocess.run([sys.executable, str(SCRIPT), "--base", str(base),
                                 "--predeploys", str(predeploys),
                                 "--predeploy-config", str(config),
                                 "--l1-signal-service", self.l1_signal_service,
                                 "--l1-inbox", self.l1_inbox,
                                 "--l1-taiko-token", self.l1_taiko_token,
                                 "--output", str(output)],
                                text=True, capture_output=True, check=False)
        return result, output


if __name__ == "__main__":
    unittest.main()
