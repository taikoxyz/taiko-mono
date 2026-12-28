"""Keep competing inputs separate from the observed Inbox history."""

import json
import unittest
from pathlib import Path

import overlap
from publication import parse


class OverlapTests(unittest.TestCase):
    rows = (
        overlap.Row(105, 1, 100, 100, 110, 10, 20, 2, 9, 100, 1, 0, 0, 0),
        overlap.Row(105, 2, 100, 100, 110, 10, 20, 2, 9, 105, 1, 0, 0, 100),
        overlap.Row(105, 3, 100, 100, 110, 10, 20, 2, 9, 110, 1, 1, 3, 105),
    )

    def test_watches_the_shared_poll_rules(self):
        self.assertIn("LanderStep.tla", overlap.sources())

    def test_only_rival_height_is_an_input(self):
        key = (105, 1, 2, 3)
        self.assertEqual(overlap.actions({key: self.rows}), [105])
        changed = tuple(r._replace(**{k: 99 for k in r._fields[2:]}) for r in self.rows)
        self.assertEqual(overlap.actions({key: changed}), [105])

    def test_observations_cannot_mix_rival_heights_or_skip_the_race(self):
        path = Path("sample").resolve()
        marker = f"ETNA-WORKSPACE {path}"
        status = "test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured"
        output = f"{marker}\nETNA {json.dumps(self.rows)}\n{status}"
        # libtest can print the running test name without a trailing newline.
        with self.assertRaises(SystemExit):
            parse("test native_overlap ... " + output, path, overlap.Row)
        histories = parse("test native_overlap ... \n" + output, path, overlap.Row)
        self.assertEqual(histories, [self.rows])
        for rows in (self.rows[:1] + self.rows[2:],
                     self.rows[:2] + (self.rows[-1]._replace(mode=101),)):
            with self.assertRaises(SystemExit):
                overlap.index([rows], {(105, 1, 2, 3)})

    def test_changed_checkpoint_parent_and_premature_send_are_detectable(self):
        first, rival, done = self.rows
        controls = set(overlap.controls({(105, 1, 2, 3): self.rows}))
        self.assertIn((first, rival, done._replace(parent=100)), controls)
        self.assertIn((first, rival._replace(sends=1), done), controls)
        self.assertIn((first, done), controls)
        self.assertNotIn(self.rows, controls)


class ArchiveTests(unittest.TestCase):
    rows = (
        overlap.ArchiveRow(3, 1, 0, 0, 1, 1, 1, 1, 1, 4),
        overlap.ArchiveRow(3, 2, 1, 1, 3, 2, 2, 2, 2, 4),
        overlap.ArchiveRow(3, 3, 1, 1, 3, 2, 3, 3, 3, 4),
        overlap.ArchiveRow(3, 4, 1, 3, 4, 3, 2, 3, 3, 4),
        overlap.ArchiveRow(3, 5, 1, 3, 4, 3, 3, 3, 3, 4),
        overlap.ArchiveRow(3, 6, 1, 3, 4, 3, 4, 4, 4, 4),
    )

    def test_replay_sends_only_the_rival_tip_and_tracks_consumer_inputs(self):
        key = (3, 1, 2, 3, 4, 5, 6)
        self.assertEqual(overlap.ARCHIVES, {(2, 1, 2, 3, 4, 5), key})
        rows = tuple(row._replace(c=0, head=0, calls=0) for row in self.rows)
        self.assertEqual(overlap.actions({key: rows}), [3])
        self.assertLessEqual({"ArchiveTrace.tla", "../Settlement.tla", "archive.rs",
                              "collect.rs", "included.rs"},
                             overlap.sources(True).keys())

    def test_mutations_cover_prefix_reexecution_and_missing_publication(self):
        controls = list(overlap.archive_controls({3: self.rows}))
        self.assertEqual(len(set(controls)), len(controls))
        self.assertNotIn(self.rows, controls)
        self.assertIn(overlap.changed(self.rows, 3, calls=4), controls)
        self.assertIn(overlap.changed(self.rows, 3, c=1), controls)
        suffix = self.rows[-1]._replace(step=4, p=3, blocks=1)
        self.assertIn(self.rows[:3] + (suffix,), controls)
        self.assertIn(overlap.changed(self.rows, head=3), controls)
        stale = tuple(row._replace(finalized=1) for row in self.rows)
        self.assertIn(stale, controls)
