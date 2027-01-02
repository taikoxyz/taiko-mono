"""The replacement branch has its own identity, even at the same height and with the same tx."""

import json
import os
import unittest
from pathlib import Path
from unittest.mock import patch

import reorg
from check import changed
from test_peer_pool import history


def switch(key):
    p, route, depth, branch = key
    parent, selected, *_ = history(key[:3])
    a = selected.receipt
    b = (0, a, 3-a)[branch]
    pending = a if not b and parent.held == a else 0
    return (
        reorg.Row(*key, 1, 0, parent.held, 0, 0, 0, 1, 0, p, 0, 0, 0),
        reorg.Row(*key, 2, 1, 0, a, 1, 1, 1, 1, 4, a, 0, 0),
        reorg.Row(*key, 3, 1, 0, a, 1, 1, 1, 1, 4, a, b, 0),
        *((reorg.Row(*key, 4, 2, 0, b, 2, 1, 1, 1, 4, a, b, 0),) if b else (
            reorg.Row(*key, 4, 2, pending, 0, 0, 0, int(bool(pending)), 0, p, a, 0, 0),
            reorg.Row(*key, 5, 2, a, 0, 0, 0, 1, 0, p, a, 0, 2 if pending else 1),
        )),
    )


class ReorgTest(unittest.TestCase):
    def test_independent_halves_cover_each_depth_prefix_and_version(self):
        grid = {(*key, b) for key in reorg.peer_pool.GRID for b in range(3)}
        self.assertEqual(grid, reorg.GRID)
        self.assertEqual(grid, reorg.DRIVEN | reorg.NATIVE)
        self.assertFalse(reorg.DRIVEN & reorg.NATIVE)
        for half in (reorg.DRIVEN, reorg.NATIVE):
            self.assertEqual(len(half), 18)
            self.assertEqual(sum(map(len, reorg.index(map(switch, half), half).values())), 78)
            self.assertEqual({key[:3] for key in half}, reorg.peer_pool.GRID)
            self.assertEqual({(*key[:2], key[3]) for key in half}, {(*k[:2], k[3]) for k in grid})

    def test_require_all_observations_in_order_and_reoffer_only_on_empty_branch(self):
        for b in range(3):
            key = (2, 4, 3, b)
            trace = switch(key)
            for bad in (trace[:-1], trace[1:], trace[::-1], trace + trace[-1:],
                        changed(trace, 1, branch=1-b), changed(trace, 1, event=3)):
                with self.assertRaises(SystemExit):
                    reorg.index([bad], {key})

    def test_link_parent_and_both_reads_of_a_to_the_importing_peer(self):
        direct = {key: history(key) for key in reorg.peer_pool.GRID}
        logs = reorg.index(map(switch, reorg.GRID))
        reorg.match_import(direct, logs)
        for key, trace in logs.items():
            for i, fields in ((0, dict(held=0)), (1, dict(tip=1)), (2, dict(receipt=0)),
                              (2, dict(paid=2)), (3, dict(stored_a=0))):
                bad = {**logs, key: changed(trace, i, **fields)}
                with self.assertRaisesRegex(SystemExit, "import"):
                    reorg.match_import(direct, bad)
        with self.assertRaisesRegex(SystemExit, "import"):
            reorg.match_import({}, logs)

    def test_independent_runs_never_receive_driven_inputs_or_answers(self):
        model = reorg.index(map(switch, reorg.GRID))
        for expected, source in ((reorg.NATIVE, None), (reorg.DRIVEN, model)):
            text = "\n".join("ETNA_REORG " + json.dumps(model[k]) for k in expected)
            inherited = {"ETNA_REORG_INPUTS": "[1]", "ETNA_IMPORT_INPUTS": "[2]"}
            with patch.dict(os.environ, inherited), patch.object(reorg.peer_pool, "run", return_value=text) as run:
                actual = reorg.observe(Path("stage"), Path("fixtures"), source)
                self.assertEqual(actual, {k: model[k] for k in expected})
                env = run.call_args.kwargs["env"]
                self.assertNotIn("ETNA_IMPORT_INPUTS", env)
                if source is None:
                    self.assertNotIn("ETNA_REORG_INPUTS", env)
                else:
                    self.assertEqual(json.loads(env["ETNA_REORG_INPUTS"]), sorted(map(list, expected)))
            for bad in (text + "\n" + text, text.replace("0", "false", 1), "ETNA_REORG []",
                        "ETNA_REORG [null]", text.replace("ETNA_REORG ", "ETNA ")):
                with patch.object(reorg.peer_pool, "run", return_value=bad), self.assertRaises(SystemExit):
                    reorg.observe(Path("stage"), Path("fixtures"), source)
        with patch.object(reorg.peer_pool, "run") as run, self.assertRaises(SystemExit):
            reorg.observe(Path("stage"), Path("fixtures"), {})
        run.assert_not_called()

    def test_controls_distinguish_same_tx_moved_from_a_to_b_and_empty_pool(self):
        logs = reorg.index(map(switch, reorg.NATIVE), reorg.NATIVE)
        all_bad = list(reorg.controls(logs))
        bad = set(all_bad)
        self.assertEqual(len(bad), len(all_bad))
        self.assertTrue(bad.isdisjoint(logs.values()))
        for key, rows in logs.items():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], bad)
                for field in reorg.Row._fields[5:]:
                    self.assertIn(changed(rows, i, **{field: getattr(row, field) ^ 1}), bad)
            if key[3] == 1:
                self.assertIn(changed(rows, 3, receipt_branch=1), bad)
            if key[3] == 0:
                self.assertIn(changed(rows, 4, submit=3-rows[4].submit), bad)
