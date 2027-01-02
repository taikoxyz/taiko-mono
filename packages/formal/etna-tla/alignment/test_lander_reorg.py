"""Check the split of reorg schedules, quote outcomes, runner polling and evidence."""

import json
import unittest
from pathlib import Path
from unittest.mock import patch

import lander_reorg as lander
from check import changed


def history(key, retry=False):
    timing, path = key
    events = {0: [1, 3, 4], 1: [1, 2, 3, 4], 2: [1, 4, 3]}[timing]
    if key == (1, 2) or retry:
        events += [4]
    if path in (0, 2) or timing == 2 and path in (1, 3):
        events += [1, 4]
    events += [4]
    rows = []
    step = 1
    for i, event in enumerate(events):
        idle = i == len(events)-1
        first = event == 4 and step == 1
        row = lander.Row(*key, event, step, *([0]*14))
        rows.append(row._replace(outcome=1 if idle else 4 if first and retry else 3 if event == 4 else 0,
                                 receipt=5 if first and retry else 0))
        if event == (3 if timing == 2 and step == 1 else 4):
            step += 1
    return tuple(rows)


class LanderReorgTests(unittest.TestCase):
    def test_all_three_interruption_points_and_both_paths_to_the_same_tip(self):
        self.assertEqual(lander.GRID, {(i, j) for i in range(3) for j in range(6)})
        self.assertEqual(lander.GRID, lander.DRIVEN | lander.NATIVE)
        self.assertFalse(lander.DRIVEN & lander.NATIVE)
        for keys in (lander.DRIVEN, lander.NATIVE):
            self.assertEqual(len(keys), 9)
            self.assertEqual({k[0] for k in keys}, {0, 1, 2})
            self.assertEqual({k[1] for k in keys}, set(range(6)))
            self.assertEqual(lander.index(map(history, keys), keys).keys(), keys)

    def test_a_poll_after_completion_and_each_intermediate_step_are_required(self):
        for key in lander.GRID:
            t = history(key)
            for bad in [t[:-1], t[1:], t[::-1], t + t[-1:], changed(t, 0, poll=0),
                        changed(t, 0, path=9), changed(t, -1, outcome=3)]:
                with self.assertRaises(SystemExit):
                    lander.index([bad], {key})
        key = (1, 2)
        t = history(key)
        with self.assertRaises(SystemExit):
            lander.index([t[:4] + t[5:]], {key})

    def test_only_first_mined_gas_outcome_can_choose_a_path(self):
        ordinary = list(map(history, lander.GRID))
        key = (1, 3)
        retried = history(key, True)
        paths = lander.group(ordinary + [retried])
        for bad in [ordinary, ordinary + [retried, retried], ordinary + [retried, ()],
                    ordinary + [history((1, 1), True), retried]]:
            with self.assertRaises(SystemExit):
                lander.group(bad)
        actual = {k: history(k) for k in lander.DRIVEN}
        self.assertIn(key, actual)
        self.assertEqual(lander.select(paths, actual), actual)
        actual[key] = changed(retried, 3, paid=1)
        self.assertEqual(lander.select(paths, actual)[key], retried)
        with self.assertRaises(SystemExit):
            lander.select(paths, {})

    def test_only_inputs_flow_to_the_driven_half(self):
        model = lander.group([*map(history, lander.GRID), history((1, 3), True)])
        for data, expected in ((model, lander.DRIVEN), (None, lander.NATIVE)):
            with patch.object(lander, "run_case") as run, patch.object(lander, "parse") as parse:
                parse.return_value = list(map(history, expected))
                logs = lander.observe(Path("client"), "exe", {}, data)
                self.assertEqual(logs.keys(), expected)
                self.assertEqual(run.call_args.args[3:6], (
                    "lander_reorg::driven" if data else "lander_reorg::native",
                    "ETNA_LANDER_REORG_INPUTS", sorted(expected) if data else None))
                parse.return_value = list(map(history, lander.GRID))
                with self.assertRaises(SystemExit):
                    lander.observe(Path("client"), "exe", {}, data)

    def test_margin_keeps_missing_parent_and_removes_only_gas_retry(self):
        logs = {key: history(key) for key in [(1, 2), (1, 3)]}
        model = {key: {False: rows} for key, rows in logs.items()}
        model[1, 3][True] = history((1, 3), True)

        def output(data):
            body = ["ETNA-WORKSPACE test"]
            for trace in data.values():
                body.extend(["ETNA-QUOTE 800 900", "ETNA " + json.dumps(trace)])
            return "\n".join([*body, "test result: ok. 1 passed; 0 failed; 0 ignored;"])

        good = output(logs)
        self.assertEqual(lander.check_margin(good, "test", model), logs)
        for bad in (good.replace("800 900", "800 801"), good.replace("ETNA-QUOTE 800 900", "", 1),
                    output({(1, 3): logs[1, 3]}),
                    output({**logs, (1, 3): model[1, 3][True]}),
                    output({**logs, (1, 2): changed(logs[1, 2], 3, missing=1)})):
            with self.assertRaises(SystemExit):
                lander.check_margin(bad, "test", model)

    def test_pause_checks_both_switch_branches_at_each_step(self):
        keys = {(t, b) for t in range(3) for b in (2, 3)}
        self.assertEqual(lander.PAUSED, keys)
        runs = {key: history(key) for key in sorted(keys)}
        runs[1, 3] = history((1, 3), True)
        model = {k: {lander.exhausted(v): v} for k, v in runs.items()}
        model[1, 3][False] = history((1, 3))

        def output(records):
            lines = ["ETNA-WORKSPACE test"]
            for rows in records.values():
                for r in rows:
                    lines.append(f"ETNA-PAUSE {r.timing} {r.path} {r.event} {r.poll} 1 1 {r.records}")
                lines.append("ETNA " + json.dumps(rows))
            return "\n".join([*lines, "test result: ok. 1 passed; 0 failed; 0 ignored;"])

        good = output(runs)
        self.assertEqual(lander.check_pause(good, "test", model), runs)
        alt = {**runs, (1, 3): model[1, 3][False]}
        self.assertEqual(lander.check_pause(output(alt), "test", model), alt)
        line = good.splitlines()[1]
        for bad in (good.replace(line, "", 1), good.replace(line, line+"\n"+line, 1),
                    good.replace(line, "ETNA-PAUSE 0 2 1 1 0 1 0", 1),
                    good.replace(line, "ETNA-PAUSE 0 2 1 1 1 0 0", 1),
                    good.replace(line, "ETNA-PAUSE 0 2 1 1 1 1 2", 1),
                    good.replace(line, "ETNA-PAUSE 2 2 1 1 1 1 0", 1),
                    output({k: rows for k, rows in runs.items() if k != (2, 2)}),
                    output({**runs, (0, 2): changed(runs[0, 2], 1, proofs=2)})):
            with self.assertRaises(SystemExit):
                lander.check_pause(bad, "test", model)

    def test_deletions_and_changes_cover_every_runner_observation(self):
        logs = {k: history(k) for k in lander.NATIVE}
        changes = list(lander.controls(logs))
        bad = set(changes)
        self.assertEqual(len(bad), len(changes))
        self.assertTrue(bad.isdisjoint(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], bad)
                for field in lander.Row._fields[3:]:
                    self.assertIn(changed(rows, i, **{field: getattr(row, field) ^ 1}), bad)
