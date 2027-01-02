"""Keep two independently verified jobs and the stale-return decision observable."""

import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import proof_success as success


def sample(first, second, mode):
    events = ([1] + ([7] if mode == 1 else []) + [2] + [3] * first + [4, 5, 6]
              + {2: [8, 9, 10], 3: [8, 9, 11, 10]}.get(mode, []) + [2] + [3] * second + [4])
    return tuple(success.Row(first, second, mode, event, *([0] * (len(success.Row._fields) - 4)))
                 for event in events)


class NativeProofs(unittest.TestCase):
    def test_plans_never_supply_proof_or_landing_outcome(self):
        self.assertEqual(success.DRIVEN | success.NATIVE,
                         {(a, b, c) for a in (0, 1) for b in (0, 1) for c in range(4)})
        self.assertFalse(success.DRIVEN & success.NATIVE)
        logs = success.index([sample(*key) for key in success.DRIVEN], success.DRIVEN)
        self.assertEqual(success.actions(logs), sorted(success.DRIVEN))
        self.assertEqual(sum(map(len, logs.values())), 80)
        self.assertEqual(success.Row._fields[-1], "calls")

    def test_lost_reply_needs_a_failed_post_and_recovery_on_the_second_job(self):
        for cases in (success.DRIVEN, success.NATIVE):
            histories = {key: sample(*key) for key in cases}
            self.assertEqual(sum(map(len, histories.values())), 80)
            for key, rows in histories.items():
                if key[2] < 2:
                    continue
                start = next(i for i, row in enumerate(rows) if row.event == 8)
                end = next(i for i, row in enumerate(rows) if row.event == 10) + 1
                prefix, outage, suffix = rows[:start], rows[start:end], rows[end:]
                changed = [rows[:i] + rows[i+1:] for i in range(start, end)]
                changed.extend([prefix + suffix, prefix + outage[::-1] + suffix,
                                prefix + outage + outage + suffix,
                                rows[:1] + outage + rows[1:start] + suffix,
                                prefix + (outage[0]._replace(event=7),) + outage[1:] + suffix])
                other = sample(key[0], key[1], 5 - key[2])
                changed.append(tuple(r._replace(mode=key[2]) for r in other))
                for altered in changed:
                    with self.subTest(key=key, events=[r.event for r in altered]), self.assertRaises(SystemExit):
                        success.index({**histories, key: altered}.values(), cases)

    def test_drop_reorder_repeat_or_switch_request(self):
        a, b = sample(0, 0, 0), sample(0, 1, 1)
        rest = [sample(*key) for key in success.DRIVEN - {a[0][:3], b[0][:3]}]
        self.assertEqual(b[1].event, 7)
        for bad in ([], [a], [a, a, b], [(), b], [a[:-1], b], [a[::-1], b],
                    [a[:2] + (a[1],) + a[3:], b], [a, b[:-1] + a[-1:]],
                    [a, b[:1] + b[2:]], [a, b[:2] + b[1:]],
                    [a, b[:2] + (b[2]._replace(mode=0),) + b[3:]]):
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
