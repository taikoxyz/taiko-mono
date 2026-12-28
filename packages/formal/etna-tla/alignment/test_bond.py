"""Exercise bond schedule coverage and the boundary between TLC and Forge."""

import json
import os
import unittest
from pathlib import Path
from unittest.mock import patch

import bond


def emit(row):
    return "BOND 0x" + "".join(f"{x:064x}" for x in row)


def results():
    cases = {}
    for mode, *heights in bond.SCHEDULES:
        lines = [emit(bond.Row(mode, h, 1, 0, 5, 1, 1234, 567, h, 121, 2000, 2))
                 for h in heights]
        cases[f"test_bond{mode}()"] = {"status": "Success", "decoded_logs": ["setup", *lines]}
    return cases


class BondTests(unittest.TestCase):
    def test_exact_schedules_and_words(self):
        logs = bond.observations(results())
        self.assertEqual((len(logs), sum(map(len, logs.values()))), (8, 79))
        self.assertEqual(logs[(8, *bond.LONG)][-1],
                         (8, 11008, 1, 0, 5, 1, 1234, 567, 11008, 121, 2000, 2))

    def test_reject_incomplete_or_ambiguous_histories(self):
        for error in ("absent", "failed", "drop", "duplicate", "swap", "wrong mode",
                      "short", "long", "non-hex", "bit", "held"):
            with self.subTest(error=error), self.assertRaises(SystemExit):
                cases = results()
                test = cases["test_bond8()"]
                rows = test["decoded_logs"]
                if error == "absent":
                    del cases["test_bond8()"]
                elif error == "failed":
                    test["status"] = "Failure"
                elif error == "drop":
                    rows.pop(4)
                elif error == "duplicate":
                    rows.append(rows[-1])
                elif error == "swap":
                    rows[1], rows[2] = rows[2], rows[1]
                elif error == "wrong mode":
                    a, b = "test_bond1()", "test_bond2()"
                    cases[a], cases[b] = cases[b], cases[a]
                elif error == "short":
                    rows[-1] = rows[-1][:-1]
                elif error == "long":
                    rows[-1] += "0"
                elif error == "non-hex":
                    rows[-1] = rows[-1][:-1] + "z"
                else:
                    row = bond.Row(8, 11008, 1, 0, 5, 1, 1234, 567, 11008, 121, 2000, 2)
                    rows[-1] = emit(row._replace(**{error: 2}))
                bond.observations(cases)

    @patch.dict(os.environ, {"ETNA_BOND_STEPS": "stale"})
    def test_only_actions_cross_into_forge_and_native_is_independent(self):
        cases = results()
        logs = bond.observations(cases)
        output = json.dumps({"alignment/BondTrace.t.sol:BondTraceTest": {"test_results": cases}})
        with patch.object(bond, "run", return_value=output) as run:
            self.assertEqual(bond.forge(Path("."), logs), logs)
            steps = run.call_args.kwargs["env"]["ETNA_BOND_STEPS"]
            self.assertEqual([int(x) for x in steps.split(",")],
                             [v for mode, *heights in sorted(bond.SCHEDULES) for h in heights
                              for v in (mode, h, 1, 0)])
            self.assertEqual(bond.forge(Path(".")), logs)
            self.assertNotIn("ETNA_BOND_STEPS", run.call_args.kwargs["env"])

    def test_controls_change_each_field_or_length(self):
        logs = bond.observations(results())
        bad = bond.controls(logs)
        self.assertEqual((len(bad), len(set(bad))), (112, 112))
        self.assertFalse(set(logs.values()).intersection(bad))
        for (mode, *heights), trace in logs.items():
            i = heights.index(10921 if mode == 8 else 128)
            for field, value in trace[i]._asdict().items():
                rows = list(trace)
                rows[i] = trace[i]._replace(**{field: value ^ 1})
                self.assertIn(tuple(rows), bad)
