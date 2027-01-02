"""Keep runtime retry decisions out of the anchor timing inputs."""

import unittest

import anchor_time as timing


class AnchorTimeTests(unittest.TestCase):
    rows = tuple(
        timing.Row(5, i, 12, 2 if i == 6 else 1, ms, 0 if i == 6 else 66, 0, 2 if i == 8 else 0)
        for i, ms in enumerate((0, 100, 300, 700, 1500, 3100, 6300, 11300), 1)
    )

    def test_only_header_delta_and_backend_samples_go_to_the_app(self):
        changed = tuple(row._replace(ms=42, header=99, canonical=99, outcome=1) for row in self.rows)
        self.assertEqual(timing.actions({5: changed}), {(5, 12, 1, 1, 1, 1, 1, 2, 1, 1)})

    def test_missing_reads_and_mixed_inputs_fail(self):
        for rows in (self.rows[:6] + self.rows[7:],
                     timing.changed(self.rows, 3, delta=1),
                     timing.changed(self.rows, 1, reply=4)):
            with self.assertRaises(SystemExit):
                timing.histories([rows], {5: (12, (1, 1, 1, 1, 1, 2, 1, 1))})

    def test_distinguishes_a_retry_from_a_halt_at_the_same_time(self):
        controls = set(timing.controls({5: self.rows}))
        self.assertIn(timing.changed(self.rows, 6, outcome=2)[:7], controls)
        self.assertIn(timing.changed(self.rows, outcome=0), controls)
        self.assertIn(timing.changed(self.rows, ms=11299), controls)
        self.assertNotIn(self.rows, controls)

    def test_extra_rust_samples_are_not_tlc_export_inputs(self):
        self.assertEqual(timing.NATIVE.keys() - timing.SAMPLES.keys(), {11, 12, 13, 14})
        self.assertEqual(timing.NATIVE[11], (1, (5,) * 7))
        self.assertEqual(timing.NATIVE[12], (2, (5,) * 8))
        with self.assertRaises(SystemExit):
            timing.histories([self.rows, self.rows], {5: (12, (1, 1, 1, 1, 1, 2, 1, 1))})
