"""Check the boundary between creating the snapshot and replaying its suffix."""

import unittest

import snapshot_archive as archive
from check import changed


class SnapshotArchiveTests(unittest.TestCase):
    # A copied DB at s=3 already holds both repeated blocks of (1,4].
    rows = (
        archive.Row(33, 1, 3, 3, 3, 0, 4, 0, 4, 0, 0, 3, 0, 1),
        archive.Row(33, 2, 3, 3, 3, 3, 4, 0, 4, 0, 0, 4, 0, 3),
        archive.Row(33, 3, 3, 3, 0, 0, 4, 0, 2, 0, 0, 4, 0, 2),
        archive.Row(33, 4, 3, 3, 1, 1, 4, 0, 3, 0, 0, 4, 0, 3),
        archive.Row(33, 5, 3, 3, 1, 1, 3, 0, 3, 0, 3, 4, 0, 0),
        archive.Row(33, 6, 3, 3, 1, 3, 4, 3, 2, 0, 3, 4, 0, 0),
        archive.Row(33, 7, 3, 3, 1, 3, 4, 3, 3, 0, 3, 4, 0, 0),
        archive.Row(33, 8, 3, 3, 1, 3, 4, 3, 4, 1, 4, 4, 123, 0),
    )

    def test_controls_require_wait_retry_and_rejection_of_covered_height(self):
        controls = list(archive.controls({33: self.rows}))
        self.assertIn(changed(self.rows, 0, outcome=3), controls)
        self.assertIn(changed(self.rows, 2, outcome=3), controls)
        self.assertIn(changed(self.rows, 1, finalized=3), controls)
        self.assertIn(changed(self.rows, 3, c=0), controls)

    def test_inputs_exclude_outcomes_and_differ_between_runs(self):
        self.assertEqual(archive.EXPORT, {(2, 2), (1, 3)})
        self.assertEqual(archive.NATIVE, {(3, 3), (1, 2)})
        rewritten = tuple(row._replace(head=11, calls=9, balance=15) for row in self.rows)
        self.assertEqual(archive.actions({33: rewritten}), [(3, 3)])

    def test_snapshot_identity_and_complete_rows(self):
        self.assertEqual(archive.index([self.rows], {(3, 3)}), {33: self.rows})
        for trace in (self.rows[1:], self.rows[:-1], changed(self.rows, 1, s=1),
                      changed(self.rows, 0, rival=2), changed(self.rows, 2, mode=13),
                      self.rows[:-1] + (self.rows[-1]._replace(step=1),)):
            with self.subTest(trace=trace), self.assertRaises(SystemExit):
                archive.index([trace], {(3, 3)})

    def test_controls_require_a_nonzero_seed_the_overlap_and_one_payment(self):
        logs = {33: self.rows}
        controls = list(archive.controls(logs))
        self.assertEqual(len(set(controls)), len(controls))
        self.assertNotIn(self.rows, controls)
        self.assertIn(changed(self.rows, 4, calls=1), controls)
        self.assertIn(changed(self.rows, 5, calls=1), controls)
        self.assertIn(changed(self.rows, 7, balance=246), controls)
        self.assertIn(changed(self.rows, 7, head=3), controls)
        self.assertIn(tuple(row._replace(finalized=3) for row in self.rows), controls)
        self.assertIn(self.rows[:5] + (self.rows[-1]._replace(step=6, p=3, blocks=1),), controls)

    def test_shared_model_and_copy_inputs_are_tracked(self):
        self.assertLessEqual(
            {"ArchiveTrace.tla", "SnapshotArchiveTrace.tla", "../Settlement.tla",
             "archive.rs", "snapshot_el.rs", "snapshot_archive.rs", "collect.rs"},
            archive.sources().keys(),
        )
