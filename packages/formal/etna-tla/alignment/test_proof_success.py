"""Keep two independently verified jobs and the stale-return decision observable."""

import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import proof_success as success


def sample(first, second, narrow):
    events = [1] + [7] * narrow + [2] + [3] * first + [4, 5, 6, 2] + [3] * second + [4]
    return tuple(success.Row(first, second, narrow, event, *([0] * (len(success.Row._fields) - 4)))
                 for event in events)


class NativeProofs(unittest.TestCase):
    def test_plans_never_supply_proof_or_landing_outcome(self):
        self.assertEqual(success.DRIVEN | success.NATIVE,
                         {(a, b, c) for a in (0, 1) for b in (0, 1) for c in (0, 1)})
        self.assertFalse(success.DRIVEN & success.NATIVE)
        logs = success.index([sample(*key) for key in success.DRIVEN], success.DRIVEN)
        self.assertEqual(success.actions(logs), sorted(success.DRIVEN))
        self.assertEqual(sum(map(len, logs.values())), 34)

    def test_drop_reorder_repeat_or_switch_request(self):
        a, b, *rest = [sample(*key) for key in sorted(success.DRIVEN)]
        self.assertEqual(b[1].event, 7)
        for bad in ([], [a], [a, a, b], [(), b], [a[:-1], b], [a[::-1], b],
                    [a[:2] + (a[1],) + a[3:], b], [a, b[:-1] + a[-1:]],
                    [a, b[:1] + b[2:]], [a, b[:2] + b[1:]],
                    [a, b[:2] + (b[2]._replace(narrow=0),) + b[3:]]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                success.index([*bad, *rest], success.DRIVEN)

    def test_controls_change_each_observation_and_each_field(self):
        logs = {key: sample(*key) for key in success.NATIVE}
        controls = list(success.controls(logs))
        self.assertEqual(len(set(controls)), len(controls))
        self.assertFalse(set(controls).intersection(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], controls)
                for field, value in zip(success.Row._fields, row):
                    amended = row._replace(**{field: value + 1})
                    self.assertIn(rows[:i] + (amended,) + rows[i+1:], controls)

    def test_only_deploy_the_pinned_verifiers_in_the_staged_fixture(self):
        with TemporaryDirectory() as temp:
            tests = Path(temp)
            (tests / "support").mkdir()
            source = tests / "support/contracts.rs"
            artifacts = tests / "bytecode.json"
            old = 'let verifier = deploy(p, owner, "MockLandProofVerifier", vec![]).await?;'
            compiled = {"InsecureSgxVerifier": "0x01", "AnyVerifier": "0x02"}
            for malformed in ("", old + "\n" + old):
                source.write_text(malformed)
                artifacts.write_text("{}")
                with self.assertRaises(SystemExit):
                    success.stage_verifiers(tests, compiled)
                self.assertEqual(source.read_text(), malformed)
                self.assertEqual(artifacts.read_text(), "{}")
            source.write_text(old)
            artifacts.write_text('{"EtnaInbox": "0x03"}')
            success.stage_verifiers(tests, compiled)
            self.assertNotIn("MockLandProofVerifier", source.read_text())
            self.assertEqual(json.loads(artifacts.read_text()), {"EtnaInbox": "0x03", **compiled})
            with self.assertRaises(SystemExit):
                success.stage_verifiers(tests, compiled)

    def test_worker_must_be_colocated_with_the_built_service(self):
        bins = {"raiko2": Path("a/raiko2"), "raiko2-sgx-service": Path("a/raiko2-sgx-service"),
                "raiko2-sgx-prover": Path("a/raiko2-sgx-prover")}
        success.worker_bins(bins)
        for change in ({"raiko2-sgx-prover": Path("b/raiko2-sgx-prover")},
                       {"raiko2-sgx-service": Path("a/wrong")}):
            with self.assertRaises(SystemExit):
                success.worker_bins({**bins, **change})
