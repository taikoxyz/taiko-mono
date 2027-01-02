"""Check both payload submission and forkchoice against all interrupted stores."""

import unittest
from itertools import product
from pathlib import Path
from unittest.mock import patch

import recovery_engine as engine
from check import changed
from test_recovery_store import trace


def history(accepted, live, replay, missing, restart):
    key = accepted, live, replay, missing, restart
    start = (4, 4, 0)
    normal = (5, 5, 1)
    idle = (0, 0, 0)
    first = normal if live else start
    replayed = (5, 4 if missing else 5, 1)
    absent = (0, 0, 0, 0)
    at_cut = (*first, 3 if live else 1) if restart == 1 else absent
    after_replay = (*replayed, 3) if restart == 3 else absent
    return (
        engine.Row(*key, 0, *absent, 5 if accepted else 0, *start, *(normal if live else idle), *first),
        engine.Row(*key, 1, *at_cut, 0, *first, *idle, *first),
        engine.Row(*key, 2, *absent, 5 if replay else 0, *first,
                   *((5, 0 if missing else 5, 1) if replay else idle), *replayed),
        engine.Row(*key, 3, *after_replay, 6, *replayed, 6, 6, 2, 6, 6, 2),
    )


class EngineTest(unittest.TestCase):
    def setUp(self):
        keys = (0, 0, 1, 0), (0, 0, 1, 1), (1, 0, 1, 0), (1, 1, 0, 0), (1, 1, 1, 0)
        self.model = {(*k, r): history(*k, r) for k, r in product(keys, (0, 1, 3))}
        self.stores = {k: trace(*k) for k in product(range(5), (1, 2, 4), range(7), (0,), (0,))}
        for (m, peer), sibling, advance in product(((1, 1), (2, 2), (3, 1), (4, 1)), (1, 2), range(4)):
            key = m, peer, 0, sibling, advance
            self.stores[key] = trace(*key)

    def test_complete_streams(self):
        rows = self.model.pop((0, 0, 1, 1, 3))
        bad_step = rows[:2] + (rows[2]._replace(step=3),) + rows[3:]
        for replacement in ([], [rows, rows], [rows[:3]], [rows[1:]], [rows[::-1]],
                            [changed(rows, 1, missing=0)], [changed(rows, 2, restart=0)], [bad_step]):
            with self.assertRaises(SystemExit):
                engine.index([*self.model.values(), *replacement])
        self.model[0, 0, 1, 1, 3] = rows
        self.assertEqual(engine.index(self.model.values()), self.model)

    def test_all_store_projections_with_their_multiplicities(self):
        self.assertEqual(engine.check_streams(self.stores, self.model), {
            (0, 0, 1, 0): 24, (0, 0, 1, 1): 8, (1, 0, 1, 0): 15,
            (1, 1, 0, 0): 60, (1, 1, 1, 0): 30,
        })
        for key, step, edit in (
                ((4, 1, 0, 0, 0), 0, dict(disk=131)),
                ((4, 1, 2, 0, 0), 2, dict(disk=132)),
                ((4, 1, 0, 2, 3), 2, dict(safe=131)),
                ((4, 1, 0, 2, 2), 2, dict(settled=128)),
                ((4, 1, 1, 0, 0), 2, dict(finals=0, safe=0, settled=0)),
                ((4, 1, 2, 0, 0), 1, dict(el=130)),
                ((4, 1, 4, 0, 0), 2, dict(finals=1, safe=131, settled=127)),
                ((0, 4, 6, 0, 0), 3, dict(safe=131)),
                ((0, 1, 0, 0, 0), 0, dict(accepted=0)),
                ((3, 1, 0, 2, 0), 0, dict(accepted=1)),
                ((0, 1, 0, 0, 0), 3, dict(accepted=0))):
            with self.subTest(key=key, step=step, edit=edit), self.assertRaises(SystemExit):
                engine.check_streams({**self.stores, key: changed(self.stores[key], step, **edit)}, self.model)
        self.stores.pop((3, 1, 0, 2, 0))
        with self.assertRaises(SystemExit):
            engine.check_streams(self.stores, self.model)

    def test_payload_only_cut_cannot_collapse_into_a_rejected_proposal(self):
        key = 1, 0, 1, 0, 1
        rows = self.model[key]
        # The explicit forkchoice and the four final heads agree in both histories.
        self.assertEqual([r[14:] for r in rows], [r[14:] for r in self.model[0, 0, 1, 0, 1]])
        for step, edit in ((0, dict(payload=0)), (0, dict(prehead=5)), (2, dict(payload=0))):
            with self.subTest(step=step, edit=edit), self.assertRaises(SystemExit):
                engine.check_streams(self.stores, {**self.model, key: changed(rows, step, **edit)})

    def test_restart_restores_the_canonical_parent_before_resubmission(self):
        # The EL may be one block ahead of the last committed ABCI file.
        for stream, expected in (((1, 0, 1, 0), (4, 4, 0, 1)),
                                 ((1, 1, 1, 0), (5, 5, 1, 3)),
                                 ((0, 0, 1, 1), (4, 4, 0, 1))):
            self.assertEqual(self.model[(*stream, 1)][1][6:10], expected)
        self.assertEqual(self.model[0, 0, 1, 1, 3][3][6:10], (5, 4, 1, 3))
        for key, rows in self.model.items():
            for step, row in enumerate(rows):
                for field in ("restored_head", "restored_safe", "restored_final", "held"):
                    with self.subTest(key=key, step=step, field=field), self.assertRaises(SystemExit):
                        altered = changed(rows, step, **{field: getattr(row, field) ^ 1})
                        engine.check_streams(self.stores, {**self.model, key: altered})

    def test_restart_cannot_change_the_call_sequence_or_hide_an_unreadable_file(self):
        for key, step, edit in (
                ((1, 0, 1, 0, 1), 2, dict(payload=0)),
                ((1, 1, 0, 0, 3), 2, dict(head=5)),
                ((0, 0, 1, 1, 3), 3, dict(restored_safe=5, presafe=5)),
                ((1, 1, 1, 0, 1), 1, dict(held=2)),
                ((1, 1, 0, 0, 1), 1, dict(held=1)),
                ((1, 1, 1, 0, 3), 3, dict(payload=0))):
            with self.subTest(key=key, step=step, edit=edit), self.assertRaises(SystemExit):
                vals = changed(self.model[key], step, **edit)
                engine.check_streams(self.stores, {**self.model, key: vals})

    def test_missing_record_and_idle_step_controls(self):
        controls = set(engine.controls(self.model))
        self.assertEqual(len(controls), 960)
        for rows in self.model.values():
            self.assertNotIn(rows, controls)
            for i in range(4):
                self.assertIn(rows[:i] + rows[i+1:], controls)
                for field in engine.Row._fields[5:]:
                    bad = rows[i]._replace(**{field: getattr(rows[i], field) ^ 1})
                    self.assertIn(rows[:i] + (bad,) + rows[i+1:], controls)

    def test_both_directions_use_inputs_only(self):
        root = Path("client")
        with patch.object(engine, "run_case") as run, \
                patch.object(engine, "parse", return_value=list(self.model.values())):
            for m in (None, self.model):
                self.assertEqual(engine.observe(root, "binary", {}, m), self.model)
            self.assertEqual([call.args[3:] for call in run.call_args_list], [
                ("native", "ETNA_ENGINE_INPUTS", None),
                ("driven", "ETNA_ENGINE_INPUTS", sorted(self.model)),
            ])
