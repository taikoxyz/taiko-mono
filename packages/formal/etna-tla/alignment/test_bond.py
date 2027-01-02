"""Exercise bond schedule coverage and the boundary between TLC and Forge."""

import json
import os
import unittest
from pathlib import Path
from unittest.mock import patch

import bond


def emit(row):
    return "BOND 0x" + "".join(f"{x:064x}" for x in row)


def results(paused=False):
    cases = {}
    for mode, *heights in bond.SCHEDULES:
        lines = [emit(bond.Row(mode, h, 1, 0, 5, 1, 1234, 567, h, 121, 2000, 2))
                 for h in heights]
        if paused:
            lines = [line.replace("BOND ", "BOND_PAUSED ") for line in lines]
        cases[f"test_bond{mode}()"] = {"status": "Success", "decoded_logs": ["setup", *lines]}
    return cases


def output(cases):
    return json.dumps({"alignment/BondTrace.t.sol:BondTraceTest": {"test_results": cases}})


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

    @patch.dict(os.environ, {"ETNA_BOND_STEPS": "stale", "ETNA_STAKING_PAUSED": "stale"})
    def test_only_actions_cross_into_forge_and_native_is_independent(self):
        cases = results()
        logs = bond.observations(cases)
        pair = [output(cases), output(results(True))]
        with patch.object(bond, "run", side_effect=pair * 2) as run:
            self.assertEqual(bond.forge(Path("."), logs), logs)
            self.assertEqual(bond.forge(Path(".")), logs)
            envs = [call.kwargs["env"] for call in run.call_args_list]
            self.assertEqual([env["ETNA_STAKING_PAUSED"] for env in envs], ["false", "true"] * 2)
            steps = envs[0]["ETNA_BOND_STEPS"]
            self.assertEqual(envs[1]["ETNA_BOND_STEPS"], steps)
            self.assertEqual([int(x) for x in steps.split(",")],
                             [v for mode, *heights in sorted(bond.SCHEDULES) for h in heights
                              for v in (mode, h, 1, 0)])
            for env in envs[2:]:
                self.assertNotIn("ETNA_BOND_STEPS", env)

    def test_require_the_same_complete_bond_history_while_paused(self):
        baseline = output(results())
        for error in ("absent", "partial", "mixed", "changed", "reversed"):
            paused = results(error != "absent")
            lines = paused["test_bond8()"]["decoded_logs"]
            if error == "partial":
                lines.pop(3)
            elif error == "mixed":
                lines.append(lines[3].replace("BOND_PAUSED ", "BOND "))
            elif error == "changed":
                lines[3] = lines[3][:-1] + "3"
            pair = [baseline, output(paused)]
            with self.subTest(error=error), patch.object(
                    bond, "run", side_effect=pair[::-1] if error == "reversed" else pair
            ), self.assertRaises(SystemExit):
                bond.forge(Path("."))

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
