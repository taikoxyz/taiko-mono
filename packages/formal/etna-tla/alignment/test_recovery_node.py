"""Keep the running node, offline home and new generation distinct on a fork."""

import json
import os
import unittest
from pathlib import Path
from unittest.mock import patch

import recovery_node as node
import recovery_reorg as fork
import snapshot_reorg
from check import changed


def schedule(key):
    # Observe generations 1 and 2 while the running node's read is on hold.
    return tuple(node.Row(*key, i, 0, *values) for i, values in enumerate((
        (0, 1, 0, 0, 1, 0, 1, 0, 0),
        (0, 1, 0, 0, 2, 0, 1, 0, 0),
        (1, 1, 0, 0, 0, 0, 3, 1, 0),
        (1, 1, 0, 0, 0, 0, 3, 0, 0),
        (2, 1, 0, 0, 0, 0, 3, 2, 0),
        (2, 1, 0, 0, 0, 0, 3, 0, 0),
        (2, 3, 0, 0, 1, 2, 3, 0, 0),
    ), 1))


class RecoveryNode(unittest.TestCase):
    def setUp(self):
        self.key = (0, 2, 6, 1)
        self.rows = schedule(self.key)

    def test_both_modes_include_every_fork_once_with_complementary_reads(self):
        self.assertEqual(node.GRID, {(*k, d) for k in fork.GRID for d in (0, 1)})
        self.assertEqual(node.NATIVE ^ node.DRIVEN, node.GRID)
        for half in (node.NATIVE, node.DRIVEN):
            self.assertEqual(len(half), 84)
            self.assertEqual({k[:3] for k in half}, fork.GRID)
            self.assertEqual({k[3] for k in half}, {0, 1})

    def test_require_a_single_ordered_history_through_the_retry(self):
        r = self.rows
        self.assertEqual(node.index([r], {self.key}), {self.key: r})
        for bad in ([], [r, r], [r[:5] + r[6:]], [r[::-1]], [r + r[-1:]],
                    [changed(r, 0, delay=0)], [changed(r, 3, event=3)]):
            with self.assertRaises(SystemExit):
                node.index(bad, {self.key})

    def test_compare_finalized_point_even_while_paused_or_halted(self):
        key = self.key[:3]
        previous = tuple(fork.Row(*key, i, 0, 2, 2, 3, 1, d, 0, g, g, 1, 0,
                                  3 if g == 2 else g, 1, 0, 1, 1, 0)
                         for i, (d, g) in enumerate(((0, 0), (0, 0), (1, 1), (2, 1), (3, 2)), 1))
        parent = {key: previous}
        node.match_finality(parent, {self.key: self.rows})
        for bad in ({}, {key: previous[:-1]}, {key: changed(previous, 2, generation=2)}):
            with self.assertRaises(SystemExit):
                node.match_finality(bad, {self.key: self.rows})
        for i in range(7):
            for field in ("checkpoint", "generation"):
                broken = changed(self.rows, i, **{field: 4})
                with self.assertRaises(SystemExit):
                    node.match_finality(parent, {self.key: broken})

    def test_delete_each_observation_and_change_each_output_in_isolation(self):
        bad = set(node.controls({self.key: self.rows}))
        self.assertEqual(len(bad), 77)
        self.assertNotIn(self.rows, bad)
        for i, row in enumerate(self.rows):
            self.assertIn(self.rows[:i] + self.rows[i+1:], bad)
            for field in node.Row._fields[5:]:
                self.assertTrue(any(len(t) == 7 and t[i] != row and
                                    changed(t, i, **{field: getattr(row, field)}) == self.rows
                                    for t in bad))

    def test_send_only_schedules_and_reject_another_archive(self):
        client = Path("client")
        workspace = (client / "crates/abci").resolve()
        model = {k: schedule(k) for k in node.GRID}
        inherited = {"ETNA_RECOVERY_NODE": "[]", "ETNA_FINAL_ANCHOR": "[]", "RUST_TEST_NOCAPTURE": "1"}
        for inputs, source in ((node.NATIVE, None), (node.DRIVEN, model)):
            lines = [f"ETNA-WORKSPACE {workspace}", "test result: ok. 1 passed; 0 failed; 0 ignored;"]
            lines.extend("ETNA " + json.dumps(model[k]) for k in inputs)
            text = "\n".join(lines)
            with patch.dict(os.environ, inherited), patch.object(snapshot_reorg, "run", return_value=text) as run:
                result = node.observe(client, model=source, traces=False)
                self.assertEqual(result, {k: model[k] for k in inputs})
                env = run.call_args.kwargs["env"]
                self.assertNotIn("RUST_TEST_NOCAPTURE", env)
                payload = {k: v for k, v in env.items() if k.startswith("ETNA_")}
                self.assertEqual(payload, {} if source is None else
                                 {"ETNA_RECOVERY_NODE": json.dumps(sorted(inputs))})
                for bad in (text.replace(str(workspace), "other"), text.replace("1 passed", "0 passed"),
                            text + "\n" + lines[0], text + "\n" + lines[-1]):
                    run.return_value = bad
                    with self.assertRaises(SystemExit):
                        node.observe(client, model=source, traces=False)
        with self.assertRaises(SystemExit):
            node.observe(client, model={}, traces=False)
