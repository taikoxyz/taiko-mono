"""Preserve local commit boundaries and the sibling selected by the parent vote."""

import unittest
from unittest.mock import patch

import progress
import roster_wire
from check import changed
from test_roster_wire import ledgers


def observed(path=2, schedule=1):
    rows = []
    for h in (133, 134):
        proposer = 1 if h == 133 else 2
        absent = path in (2, 4) if h == 133 else schedule == 3
        flag = 1 if absent else 2
        seen_a = 1 if h == 133 and schedule == 4 else 2
        seen_b = 1 if h == 133 and schedule == 3 else 2
        for event in range(1, 8):
            left, right = h - int(event < 7), h - int(event < 6)
            target = 128 if schedule == 1 else h-4-int(event == 1)
            late = schedule == 1 and event == 2 and h == 133
            rows.append(progress.Vote(
                1, 4, path, schedule, event, h, proposer, left, right, left-4, right-4,
                h-4-int(event == 1), h-4-int(event == 1 or late),
                target, target, 1, 1, 0 if event == 1 else flag, 3 if event == 1 else 2-flag,
                (0, proposer, 3, 3, 3, 3, 3)[event-1], (0, 0, 0, 2, 3, 3, 3)[event-1],
                seen_a * (event == 7), seen_b * (event >= 6)))
    return tuple(rows)


def refresh(rows):
    held = rows[-1]
    waiting = held._replace(event=8, target_a=130, ready_a=0)
    matched_b = waiting._replace(event=9, target_b=130)
    return (*rows, waiting, matched_b, matched_b._replace(event=10, ready_a=1))


class TestProgress(unittest.TestCase):
    def setUp(self):
        self.stores = roster_wire.index_stores(ledgers())

    def test_commit_selects_the_observed_branch_and_keeps_it_until_the_next_commit(self):
        for path in (1, 2):
            rows = progress.join(self.stores, observed(path))
            self.assertEqual([r.snap for r in rows], [132] * 6 + [133] * 7 + [134])
            self.assertEqual([r.eff for r in rows], [2001] * 6 + [1999 + path] * 7 + [2000])

    def test_reject_unknown_post_and_nonconsecutive_commit(self):
        for i, fields in [(6, dict(miss=2)), (6, dict(applied_a=134)),
                          (6, dict(height=134)), (13, dict(miss=2))]:
            with self.subTest(i=i, fields=fields), self.assertRaises(SystemExit):
                progress.join(self.stores, changed(observed(), i, **fields))

    def test_only_the_four_inputs_cross_into_the_driver(self):
        expected = {(p, r, k, t) for p in range(1, 4) for r in (3, 4)
                    for k in range(1, 5) for t in range(1, 5)}
        self.assertEqual(progress.INPUTS, expected)
        cases = []
        for p, r, k, t in sorted(expected):
            events = refresh(observed(k)) if t == 1 else observed(k, t)
            cases.append(tuple(v._replace(profile=p, route=r, miss=v.miss if p == 1 or v.event == 1 else 0)
                               for v in events))
        model = [progress.join(self.stores, case) for case in cases]
        with self.assertRaisesRegex(SystemExit, "Incomplete"):
            progress.index([model[0][:-1], *model[1:]])
        with patch("progress.tlc", return_value=model), patch("progress.compare"), \
                patch("progress.replay", return_value=cases) as replay:
            progress.verify(None, None, self.stores, False)
        self.assertEqual(len(replay.call_args_list), 2)
        self.assertIsNone(replay.call_args_list[0].args[2])
        self.assertEqual(set(replay.call_args_list[1].args[2]), expected)

    def test_only_the_next_proposer_selects_the_commit_and_preserves_its_parent(self):
        for path in (1, 2):
            for schedule in (2, 3, 4):
                with self.subTest(path=path, schedule=schedule):
                    rows = progress.join(self.stores, observed(path, schedule))
                    a = 1 if schedule == 4 else 2
                    b = 1 if schedule == 3 else 2
                    self.assertEqual((rows[6].seen_a, rows[6].seen_b), (a, b))
                    self.assertEqual(rows[8].embedded, b)
                    self.assertEqual(rows[-1].count_a, (1 if path == 1 else 4) if b == 1 else 0)
                    self.assertEqual([r.snap for r in rows[6:-1]], [133] * 7)
                    bad = progress.controls({rows[0][:4]: rows})
                    self.assertNotIn(rows, bad)
                    self.assertEqual(len(set(bad)), len(bad))
                    for i, fields in [(5, dict(seen_b=3-b)), (6, dict(seen_a=3-a)),
                                      (8, dict(embedded=3-b)), (8, dict(miss=b-1))]:
                        self.assertIn(changed(rows, i, **fields), bad)
                    if schedule == 3:
                        other = 4 if path == 1 else 1
                        self.assertIn(changed(rows, 13, count_a=other), bad)

    def test_reject_a_complete_successor_copied_from_the_other_seen_commit(self):
        a, b = (progress.join(self.stores, observed(2, schedule)) for schedule in (3, 4))
        controls = progress.controls({a[0][:4]: a, b[0][:4]: b})
        for prefix, other in ((a, b), (b, a)):
            changed_block = tuple(row._replace(schedule=prefix[0].schedule) for row in other[7:])
            self.assertIn(prefix[:7] + changed_block, controls)

    def test_detect_differences_even_after_both_workers_or_commits_converge(self):
        rows = progress.join(self.stores, observed())
        bad = progress.controls({rows[0][:4]: rows})
        self.assertNotIn(rows, bad)
        self.assertEqual(len(set(bad)), len(bad))
        for i, fields in [(1, dict(final_b=129)), (3, dict(precommits=3)),
                          (5, dict(applied_a=133)), (6, dict(count_a=1)),
                          (8, dict(embedded=1)), (12, dict(seen_b=1)),
                          (13, dict(target_a=130))]:
            self.assertIn(changed(rows, i, **fields), bad)
        for i in range(len(rows)):
            self.assertIn(rows[:i] + rows[i+1:], bad)

    def test_worker_observations_cannot_rewrite_the_committed_state(self):
        rows = progress.join(self.stores, refresh(observed()))
        self.assertEqual([(r.target_a, r.ready_a, r.target_b, r.ready_b) for r in rows[-4:]],
                         [(128, 1, 128, 1), (130, 0, 128, 1), (130, 0, 130, 1), (130, 1, 130, 1)])
        self.assertEqual({r.snap for r in rows[-4:]}, {134})
        bad = progress.controls({rows[0][:4]: rows})
        self.assertEqual(len(set(bad)), len(bad))
        for i, fields in [(14, dict(ready_a=1)), (14, dict(target_b=130)),
                          (15, dict(ready_a=1)), (15, dict(target_b=129)),
                          (16, dict(ready_a=0)), (16, dict(snap=133))]:
            self.assertIn(changed(rows, i, **fields), bad)
