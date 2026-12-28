"""Check the observations used for same-domain client replacement."""

import unittest
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory

from check import changed
from rollout import DRIVEN, NATIVE, Raw, controls, index, project, select_binary


class RolloutTest(unittest.TestCase):
    # A planned stop. The previous binary commits the boundary, the new one stays paused.
    raw = (
        Raw(2, 0, 1, 1, 1, 2, 2, 65, 65, 10, 13, 14, 0, 1, 1, 0),
        Raw(2, 0, 1, 2, 0, 2, 2, 65, 70, 14, 14, 14, 0, 0, 1, 0),
        Raw(2, 0, 1, 3, 1, 2, 2, 70, 70, 14, 15, 15, 3, 1, 1, 0),
        Raw(2, 0, 1, 4, 2, 2, 2, 70, 70, 15, 15, 15, 3, 1, 1, 0),
    )

    def test_schedules_partition_the_three_input_choices(self):
        self.assertFalse(set(NATIVE) & DRIVEN)
        self.assertEqual(set(NATIVE) | DRIVEN, set(product((1, 2), (0, 1), (0, 1))))
        self.assertEqual(len(set(NATIVE.values())), len(NATIVE))

    def test_restart_preserves_the_planned_stop(self):
        rows = project(self.raw)
        self.assertEqual([r.advance for r in rows], [2, 0, 1, 0])
        self.assertEqual([r.fresh for r in rows], [0, 0, 1, 1])
        self.assertEqual(index([rows], {(2, 0, 1)}), {(2, 0, 1): rows})
        for broken in (rows[:-1], rows[1:], changed(rows, 1, kind=1), changed(rows, 2, event=4)):
            with self.subTest(broken=broken), self.assertRaises(SystemExit):
                index([broken], {(2, 0, 1)})
        with self.assertRaises(SystemExit):
            index([rows, rows], {(2, 0, 1)})

    def test_reject_discontinuous_or_wrong_target_before_compression(self):
        for broken in ((), changed(self.raw, 0, observed=15), changed(self.raw, 3, head=16),
                       changed(self.raw, 1, observed=13), changed(self.raw, 2, before=13), changed(self.raw, 3, head=14),
                       changed(self.raw, 2, anchor=71), changed(self.raw, 3, anchor=69),
                       changed(self.raw, 1, target=71), changed(self.raw, 0, anchor=70)):
            with self.subTest(broken=broken), self.assertRaises(SystemExit):
                project(broken)

    def test_shutdown_tail_cannot_substitute_for_live_progress(self):
        self.assertEqual(project(changed(self.raw, 0, observed=11))[0].advance, 1)

    def test_offline_head_must_stay_on_the_retained_commit(self):
        cold = changed(self.raw, 1, head=15)
        aligned = cold[:2] + tuple(r._replace(before=r.before + 1, observed=r.observed + 1,
                                              head=r.head + 1) for r in cold[2:])
        with self.assertRaises(SystemExit):
            project(aligned)

    def test_controls_include_state_loss_and_an_invented_commit(self):
        rows = project(self.raw)
        bad = list(controls({(2, 0, 1): rows}))
        self.assertEqual(len(bad), len(set(bad)))
        self.assertNotIn(rows, bad)
        self.assertIn(changed(rows, 3, kept=0), bad)
        self.assertIn(changed(rows, 3, advance=1), bad)
        self.assertIn(changed(rows, 3, cause=0), bad)

    def test_only_the_test_launcher_can_select_a_binary(self):
        with TemporaryDirectory() as temp:
            path = Path(temp, "process.rs")
            old = 'std::process::Command::new(env!("CARGO_BIN_EXE_taiko-client"))'
            for bad in ("", old + old):
                path.write_text(bad)
                with self.assertRaises(SystemExit):
                    select_binary(path)
                self.assertEqual(path.read_text(), bad)
            path.write_text(old)
            select_binary(path)
            self.assertEqual(path.read_text(), "std::process::Command::new(crate::selected_client())")
