"""Keep execution evidence separate from the three supplied schedule inputs."""

import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import reference as ref


def history(key):
    age, delay, rival = key
    first = ref.Row(age, delay, rival, 1, 0, 4, 1, age, 1, 1, 1, age+delay+1, 0, 2, 2, rival, 0, 1)
    second = first._replace(step=2, p=rival, check_age=3, history_reads=0, mined_age=4,
                            receipt=1, outcome=3, checkpoint=4, parent=rival)
    last = ref.Row(*key, 3, *([0]*10), 1, 4, rival, 0)
    return first, second, last


class ReferenceTests(unittest.TestCase):
    def test_complete_distinct_schedules_through_idle(self):
        ages = {255, 256, 257, 8189, 8190, 8191, 8192}
        grid = {(a, 0, r) for a in ages for r in (0, 2, 4)}
        grid.update((a, 1, r) for a in ages if a < 8191 for r in (0, 2))
        self.assertEqual(ref.DRIVEN | ref.NATIVE, grid)
        self.assertEqual((len(ref.DRIVEN), len(ref.NATIVE)), (16, 15))
        self.assertFalse(ref.DRIVEN & ref.NATIVE)
        for inputs in (ref.NATIVE, ref.DRIVEN):
            self.assertEqual({key[2] for key in inputs}, {0, 2, 4})
            self.assertTrue({8190, 8191}.issubset(key[0] for key in inputs))
        logs = [history(k) for k in ref.DRIVEN | ref.NATIVE]
        self.assertEqual(set(ref.index(logs)), ref.DRIVEN | ref.NATIVE)
        a, b, c = logs[-1]
        for bad in ([], [()], [logs[-1]]*2, [(a, c)], [(a, b)], [(a, c, b)],
                    [(a, b._replace(rival=1), c)], [(a._replace(outcome=1), b, c)]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                ref.index(logs[:-1]+bad)

    def test_native_gets_no_inputs_driven_gets_no_outcomes(self):
        model = {k: history(k) for k in ref.DRIVEN | ref.NATIVE}
        for native in (False, True):
            keys = ref.NATIVE if native else ref.DRIVEN
            with patch("reference.run_case") as run, patch("reference.parse") as parse:
                parse.return_value = [model[k] for k in keys]
                observed = ref.observe(Path("client"), "test", {}, None if native else model)
                self.assertEqual(observed.keys(), keys)
                self.assertEqual(run.call_args.args[-1], None if native else sorted(keys))
                parse.return_value = list(model.values())
                with self.assertRaises(SystemExit):
                    ref.observe(Path("client"), "test", {}, None if native else model)

    def test_only_the_gas_boundary_branches_and_both_paths_are_required(self):
        ordinary = [history(k) for k in ref.DRIVEN | ref.NATIVE]
        failures = [ref.changed(history(k), 0, receipt=3) for k in ((255, 1, 0), (255, 1, 2))]
        complete = ordinary + failures
        model = ref.group(complete)
        self.assertEqual(len(model), 31)
        self.assertEqual(sum(map(len, model.values())), 33)
        for bad in (ordinary, complete[:-1], complete + failures,
                    complete + [ref.changed(history((256, 1, 0)), 0, receipt=3)],
                    complete + [()]):
            with self.assertRaises(SystemExit):
                ref.group(bad)
        chosen = {k: model[k][False] for k in ref.DRIVEN}
        with self.assertRaises(SystemExit):
            ref.require_retry(chosen, {})
        key = (255, 1, 0)
        chosen[key] = failures[0]
        ref.require_retry(chosen, {})
        self.assertEqual(ref.select(model, chosen), chosen)
        # No timing or lookup field may steer which gas branch is compared.
        chosen[key] = ref.changed(chosen[key], 0, mined_age=256)
        self.assertNotEqual(ref.select(model, chosen), chosen)

    def test_controlled_first_estimate_must_settle_without_a_retry(self):
        def output(quote="ETNA-QUOTE 800 900", gas="ETNA-GAS 900 820 1", status=1):
            lines = ["ETNA-WORKSPACE test"]
            for key in ((255, 1, 0), (255, 1, 2)):
                first, _, idle = history(key)
                rows = [first._replace(receipt=status, outcome=3), idle._replace(step=2)]
                lines.extend([quote, gas, "ETNA " + json.dumps(rows)])
            return "\n".join([*lines, "test result: ok. 1 passed; 0 failed; 0 ignored; 2 filtered out"])
        self.assertEqual(set(ref.margin_logs(output(), Path("test"))), {(255, 1, 0), (255, 1, 2)})
        for bad in (output(quote=""), output(quote="ETNA-QUOTE 800 899"),
                    output(gas="ETNA-GAS 800 780 1"), output(gas=""),
                    output(status=3), output(gas="ETNA-GAS 900 901 1")):
            with self.assertRaises(SystemExit):
                ref.margin_logs(bad, Path("test"))

    def test_numbered_reads_survive_when_there_is_no_pre_send_history_call(self):
        key = (255, 1, 2)
        failed, retry, idle = history(key)
        failed = failed._replace(history_reads=2, canonical_reads=3, receipt=3, outcome=4,
                                 contract_history=1)
        retry = retry._replace(p=0, proofs=0, check_age=257, mined_age=258,
                               history_reads=1, contract_history=1)
        logs = ref.index([(failed, retry, idle)], {key})
        edits = list(ref.controls(logs))
        self.assertEqual(len(set(edits)), len(edits))
        self.assertIn((failed._replace(canonical_reads=1), retry, idle), edits)
        self.assertIn((failed._replace(history_reads=1), retry, idle), edits)
        self.assertIn((failed, retry._replace(canonical_reads=0), idle), edits)
        self.assertIn((failed, retry, idle._replace(canonical_reads=1)), edits)

    def test_reverse_controls_cover_the_paid_revert_and_next_parent(self):
        key = (8190, 1, 2)
        rows = history(key)
        a, b, c = rows
        edits = list(ref.controls({key: rows}))
        self.assertEqual(len(set(edits)), len(edits))
        self.assertNotIn(rows, edits)
        self.assertIn((a, c), edits)
        self.assertIn((a._replace(receipt=0, mined_age=0, submissions=0), b, c), edits)
        self.assertIn((a, b._replace(p=0), c), edits)
        self.assertIn((a, b._replace(parent=0), c._replace(parent=0)), edits)

    def test_each_creation_artifact_must_match_the_build(self):
        with TemporaryDirectory() as root:
            out = Path(root)
            items = {"EtnaInbox": "EtnaInbox", "EtnaSignalService": "EtnaSignalService",
                     "MockLandProofVerifier": "EtnaInboxTestBase", "ERC1967Proxy": "ERC1967Proxy"}
            expected = {}
            for i, (name, unit) in enumerate(items.items()):
                dest = out / (unit+".sol") / (name+".json")
                dest.parent.mkdir()
                expected[name] = f"0x60{i}0"
                dest.write_text(json.dumps({"bytecode": {"object": expected[name]}}))
            ref.match_artifacts(out, expected)
            for name in items:
                for code in (None, "0x", "0xff"):
                    with self.subTest(name=name, code=code), self.assertRaisesRegex(SystemExit, name):
                        ref.match_artifacts(out, {**expected, name: code})
