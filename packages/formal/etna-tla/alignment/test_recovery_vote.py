"""Check the timed restart comparison independently of Rust and TLC."""

import unittest
from unittest.mock import patch

import recovery_vote as vote
import restart
from check import changed


def sample(key):
    return tuple(vote.Row(key[0], step, *([0] * 11)) for step in key[1:])


class RecoveryVote(unittest.TestCase):
    def test_every_admission_has_one_delayed_run_and_two_cuts_have_fast_controls(self):
        source = restart.GENERATION_EXIT | restart.PROPOSAL_REFRESH | restart.COMMIT_REFRESH
        delayed = {k for k in vote.GRID if 46 in k}
        self.assertEqual(len(delayed), 22)
        self.assertEqual({tuple(s for s in k if s not in (46, 47, 48, 49)) for k in delayed}, source)
        immediate = {k for k in vote.GRID if 46 not in k and 50 not in k}
        self.assertEqual(immediate, {(*k, 49) for k in source if k[0] in (352, 412)})
        for k in delayed:
            self.assertEqual(k.count(46), 1)
            self.assertEqual(k.count(47), 1)
            self.assertEqual(k[k.index(46) - 1], 14)
            self.assertEqual(k[k.index(47) - 1], 33 if 33 in k else 46)
            self.assertEqual(k[-2:], (48 if k[0] in (382, 452, 532) else 30, 49))

    def test_each_higher_target_has_a_record_miss_and_no_backoff(self):
        previous = restart.PROPOSAL_REFRESH | restart.COMMIT_REFRESH
        pairs = {k for k in vote.GRID if 50 in k}
        self.assertEqual(len(pairs), 15)
        self.assertEqual({tuple(s for s in k if s not in (48, 49, 50)) for k in pairs},
                         {k for k in previous if 23 in k})
        for k in pairs:
            self.assertEqual(k.count(50), 1)
            self.assertEqual(k[k.index(50) - 1], 14)
            self.assertTrue({46, 47}.isdisjoint(k))
            self.assertEqual(k[-2:], (48 if k[0] in (452, 532) else 30, 49))

    def test_coverage_rejects_each_missing_barrier_and_duplicate_or_mixed_runs(self):
        rows = {k: sample(k) for k in vote.GRID}
        self.assertEqual(vote.index(rows.values()), rows)
        for k, path in rows.items():
            other = [v for key, v in rows.items() if key != k]
            for bad in ([], [path, path], [changed(path, -1, mode=101)]):
                with self.assertRaises(SystemExit):
                    vote.index([*other, *bad])
            for i in range(len(path)):
                with self.assertRaises(SystemExit):
                    vote.index([*other, path[:i] + path[i+1:]])

    def test_timed_histories_must_refine_the_previous_observations(self):
        rows = {k: sample(k) for k in vote.GRID}
        old = {k: tuple(restart.OwnerRow(*r[:10]) for r in sample(k))
               for k in restart.GENERATION_EXIT | restart.PROPOSAL_REFRESH | restart.COMMIT_REFRESH}
        for k in rows:
            if 50 in k:
                rows[k] = tuple(r._replace(phase=1, target=42) if i >= k.index(50) else r
                                for i, r in enumerate(rows[k]))
        vote.match_admission(old, rows)
        for k, path in rows.items():
            for i, row in enumerate(path):
                if row.step < 46:
                    with self.assertRaises(SystemExit):
                        vote.match_admission(old, rows | {k: changed(path, i, event=1)})
        for missing in (old, rows):
            with self.assertRaises(SystemExit):
                vote.match_admission({} if missing is old else old, {} if missing is rows else rows)

    def test_input_only_replay_and_strict_integers(self):
        logs = {k: sample(k) for k in vote.GRID}
        with patch.object(vote, "replay", return_value=logs.values()) as run:
            self.assertEqual(vote.observe("stage"), logs)
            run.assert_called_once_with("stage", "restart::handshake::recovery_vote::replay",
                                        None, ignored=True)
            self.assertEqual(vote.observe("stage", logs), logs)
            self.assertEqual(set(run.call_args.args[2]), vote.GRID)
            k = next(iter(logs))
            for value in (False, -1, "0"):
                run.return_value = (logs | {k: changed(logs[k], -1, reads=value)}).values()
                with self.assertRaises(SystemExit):
                    vote.observe("stage")
            with self.assertRaises(SystemExit):
                vote.observe("stage", {})

    def test_negative_controls_cover_time_reads_evidence_and_saved_vote(self):
        for k in vote.GRID:
            path = sample(k)
            controls = list(vote.controls({k: path}))
            self.assertEqual(len(controls), len(set(controls)))
            self.assertNotIn(path, controls)
            for field in ("disk", "event", "second", "reads", "evidence"):
                self.assertTrue(any(len(t) == len(path) and t[-1] != path[-1] and
                                    changed(t, -1, **{field: 0}) == path for t in controls))

    def test_same_disk_code_does_not_hide_a_different_prevote(self):
        for before, after in ((37, 38), (38, 37)):
            k = next(k for k in vote.GRID if k[0] == 432)
            path = changed(sample(k), -1, disk=3, event=before)
            self.assertIn(changed(path, -1, event=after), vote.controls({k: path}))

    def test_record_miss_requires_the_new_unmatched_target_until_exit(self):
        k = next(k for k in vote.GRID if 50 in k and k[0] == 432)
        pre = tuple(restart.OwnerRow(*r[:10])._replace(
            phase=3 if r.step in (29, 30) else 2, target=40) for r in sample(k) if r.step < 46)
        paired = vote.record_status(pre)
        for before, after in zip(pre, paired):
            if before.step in (31, 33, 32, 27):
                self.assertEqual(after, before._replace(phase=1, target=42))
            elif before.step in (29, 30):
                self.assertEqual(after, before._replace(target=42))
            else:
                self.assertEqual(after, before)
