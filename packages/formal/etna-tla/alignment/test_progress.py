"""Preserve local commit boundaries and the sibling selected by the parent vote."""

import unittest
from contextlib import redirect_stdout
from io import StringIO
from unittest.mock import patch

import progress
import roster_wire
from check import changed
from test_roster_wire import ledgers


def observed(path=2, schedule=1):
    rows = []
    saved_a = 1 if schedule == 4 else 2
    saved_b = 1 if schedule == 3 or schedule >= 5 else 2
    confirmed = 1 if schedule in (3, 6, 7, 9) else 2

    def view(tip, saved):
        return {132: (0, 0), 133: (saved, 0), 134: (confirmed, 1)}[tip]

    for h in (133, 134):
        proposer = 1 if h == 133 else 2
        absent = path in (2, 4) if h == 133 else confirmed == 1
        flag = 1 if absent else 2
        seen_a = saved_a if h == 133 else 2
        seen_b = saved_b if h == 133 else 2
        events = list(range(1, 8))
        if h == 134 and schedule in (5, 6):
            events.insert(1 if schedule == 5 else 2, 11)
        if h == 134 and schedule >= 7:
            events[1:1] = [11, 12, 13] if schedule <= 8 else [11, 14, 15, 16, 12, 13]
        for event in events:
            if event in (14, 15, 16):
                rows.append(rows[-1]._replace(event=event, live_b=0, target_b=0 if event == 14 else 129,
                                              ready_b=int(event == 16)))
                continue
            if event in (11, 12, 13):
                present = (event == 11 and schedule != 6) or (event == 13 and schedule in (8, 10))
                rows.append(rows[-1]._replace(event=event, live_b=2 if present else 1))
                continue
            left, right = h - int(event < 7), h - int(event < 6)
            live = 0
            if right == 133:
                live = saved_b if h == 133 or event == 1 else confirmed
            target = 128 if schedule == 1 else h-4-int(event == 1)
            late = schedule == 1 and event == 2 and h == 133
            rows.append(progress.Vote(
                1, 4, path, schedule, event, h, proposer, left, right, left-4, right-4,
                h-4-int(event == 1), h-4-int(event == 1 or late),
                target, target, 1, 1, 0 if event == 1 else flag, 3 if event == 1 else 2-flag,
                (0, proposer, 3, 3, 3, 3, 3)[event-1], (0, 0, 0, 2, 3, 3, 3)[event-1],
                seen_a * (event == 7), seen_b * (event >= 6), live,
                *view(left, saved_a), *view(right, saved_b)))
    return tuple(rows)


def refresh(rows):
    held = rows[-1]
    waiting = held._replace(event=8, target_a=130, ready_a=0)
    matched_b = waiting._replace(event=9, target_b=130)
    return (*rows, waiting, matched_b, matched_b._replace(event=10, ready_a=1))


class TestProgress(unittest.TestCase):
    def setUp(self):
        self.stores = roster_wire.index_stores(ledgers())

    def test_batches_pair_every_schedule_with_its_controls_and_check_every_result(self):
        a, b = (progress.join(self.stores, observed(2, schedule)) for schedule in (5, 6))
        logs = {h[0][:4]: h for h in (a, b)}
        controls = [a[:-1], b[:-1], b[1:]]

        def run(subset):
            with redirect_stdout(StringIO()):
                progress.compare(None, "RosterProgress", "ProgressTrace", progress.Row, logs, logs,
                                 logs, lambda _: subset, False, control_batch=1,
                                 control_key=lambda h: h[0][:4])

        with patch("restart.tlc", side_effect=[{a}, {b}, {b}]) as tlc:
            run(controls)
            self.assertEqual([set(call.args[2]) for call in tlc.call_args_list],
                             [{a, controls[0]}, {b, controls[1]}, {b, controls[2]}])
        with patch("restart.tlc", return_value={a}), self.assertRaisesRegex(SystemExit, "Unchecked"):
            run(controls[:1])
        for final in (set(), {b, controls[2]}):
            with patch("restart.tlc", side_effect=[{a}, {b}, final]), self.assertRaisesRegex(SystemExit, "Missing"):
                run(controls)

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
                    for k in range(1, 5) for t in range(1, 11)}
        self.assertEqual(progress.INPUTS, expected)
        cases = []
        for p, r, k, t in sorted(expected):
            events = refresh(observed(k)) if t == 1 else observed(k, t)
            cases.append(tuple(v._replace(profile=p, route=r, miss=v.miss if p == 1 or v.embedded == 0 else 0)
                               for v in events))
        model = [progress.join(self.stores, case) for case in cases]
        with self.assertRaisesRegex(SystemExit, "Incomplete"):
            progress.index([model[0][:-1], *model[1:]])
        early = list(model[4])
        early[8], early[9] = early[9], early[8]
        with self.assertRaisesRegex(SystemExit, "Incomplete"):
            progress.index([*model[:4], tuple(early), *model[5:]])
        restored = list(model[7])
        restored[9], restored[10] = restored[10], restored[9]
        with self.assertRaisesRegex(SystemExit, "Incomplete"):
            progress.index([*model[:7], tuple(restored), *model[8:]])
        for i in (9, 10, 11):
            cold = list(model[8])
            cold[i], cold[i+1] = cold[i+1], cold[i]
            with self.assertRaisesRegex(SystemExit, "Incomplete"):
                progress.index([*model[:8], tuple(cold), *model[9:]])
        # Rust and TLC can enumerate the same four inputs in different orders.
        with patch("progress.tlc", return_value=model), patch("progress.compare") as compare, \
                patch("progress.replay", side_effect=[cases[::-1], cases[1:]+cases[:1]]) as replay:
            progress.verify(None, None, self.stores, False)
        expected_rows, driven, native = compare.call_args.args[4:7]
        self.assertEqual(expected_rows, driven)
        self.assertEqual(expected_rows, native)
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

    def test_late_vote_changes_the_live_commit_only_during_new_height(self):
        early, late = (progress.join(self.stores, observed(2, schedule)) for schedule in (5, 6))
        for rows in (early, late):
            self.assertEqual((rows[6].seen_b, rows[7].live_b), (1, 1))
            self.assertEqual([r.live_b for r in rows[-2:]], [0, 0])
            i = next(i for i, r in enumerate(rows) if r.event == 11)
            bad = progress.controls({rows[0][:4]: rows})
            self.assertNotIn(rows, bad)
            self.assertIn(changed(rows, i, live_b=3-rows[i].live_b), bad)
            self.assertIn(rows[:i]+rows[i+1:], bad)
        self.assertEqual([(r.event, r.live_b, r.embedded) for r in early[8:10]],
                         [(11, 2, 0), (2, 2, 2)])
        self.assertEqual([(r.event, r.live_b, r.embedded) for r in late[8:10]],
                         [(2, 1, 1), (11, 1, 1)])
        self.assertEqual((early[-1].count_a, late[-1].count_a), (0, 4))

    def test_new_state_uses_seen_commit_before_replaying_the_wal_prefix(self):
        prefix, retained = (progress.join(self.stores, observed(2, s)) for s in (7, 8))
        bad = progress.controls({rows[0][:4]: rows for rows in (prefix, retained)})
        self.assertEqual(len(set(bad)), len(bad))
        for rows, other, flag, count in ((prefix, retained, 1, 4), (retained, prefix, 2, 0)):
            with self.subTest(schedule=rows[0].schedule):
                self.assertEqual([(r.event, r.live_b, r.embedded) for r in rows[8:12]],
                                 [(11, 2, 0), (12, 1, 0), (13, flag, 0), (2, flag, flag)])
                self.assertEqual({(r.rpc_b, r.canonical_b, r.snap) for r in rows[8:12]}, {(1, 0, 133)})
                self.assertEqual((rows[-1].rpc_b, rows[-1].canonical_b, rows[-1].count_a), (flag, 1, count))
                self.assertNotIn(rows, bad)
                for i in (9, 10):
                    self.assertIn(rows[:i]+rows[i+1:], bad)
                    self.assertIn(changed(rows, i, live_b=3-rows[i].live_b), bad)
                    self.assertIn(changed(rows, i, rpc_b=2), bad)
                swapped = tuple(r._replace(schedule=rows[0].schedule) for r in other[10:])
                self.assertIn(rows[:10]+swapped, bad)

    def test_reopening_the_app_loses_trust_until_the_record_returns(self):
        logs = {}
        for schedule in (7, 8, 9, 10):
            rows = progress.join(self.stores, observed(2, schedule))
            logs[rows[0][:4]] = rows
        bad = progress.controls(logs)
        self.assertEqual(len(set(bad)), len(bad))
        for s, other, warm_schedule, flag in ((9, 10, 7, 1), (10, 9, 8, 2)):
            rows = logs[1, 4, 2, s]
            self.assertNotIn(rows, bad)
            self.assertEqual([(r.event, r.live_b, r.target_b, r.ready_b) for r in rows[8:14]],
                             [(11, 2, 129, 1), (14, 0, 0, 0), (15, 0, 129, 0), (16, 0, 129, 1),
                              (12, 1, 129, 1), (13, flag, 129, 1)])
            self.assertEqual({(r.applied_b, r.final_b, r.rpc_b, r.canonical_b, r.snap)
                              for r in rows[8:14]}, {(133, 129, 1, 0, 133)})
            for i in (9, 10, 11):
                self.assertIn(rows[:i]+rows[i+1:], bad)
                for fields in (dict(ready_b=1-rows[i].ready_b), dict(target_b=130),
                               dict(live_b=1), dict(rpc_b=2), dict(applied_b=134),
                               dict(cut_b=130), dict(canonical_b=1)):
                    self.assertIn(changed(rows, i, **fields), bad)
            self.assertIn(changed(rows, 9, target_b=129), bad)
            self.assertIn(changed(rows, 10, target_b=0), bad)
            self.assertIn(changed(rows, 10, ready_b=1), bad)
            sibling = logs[1, 4, 2, other]
            self.assertIn(rows[:13]+tuple(r._replace(schedule=s) for r in sibling[13:]), bad)
            warm = logs[1, 4, 2, warm_schedule]
            self.assertEqual(rows[:9]+rows[12:], tuple(r._replace(schedule=s) for r in warm))
            self.assertIn(rows[:9]+rows[12:], bad)

    def test_each_commit_query_switches_only_at_the_local_successor(self):
        early, late = (progress.join(self.stores, observed(2, schedule)) for schedule in (5, 6))
        for rows in (early, late):
            self.assertEqual((rows[5].rpc_a, rows[5].rpc_b), (0, 1))
            self.assertEqual((rows[6].rpc_a, rows[6].rpc_b), (2, 1))
            self.assertEqual((rows[-2].canonical_a, rows[-2].canonical_b), (0, 1))
            self.assertEqual((rows[-1].canonical_a, rows[-1].canonical_b), (1, 1))
            self.assertEqual(rows[-1].rpc_a, rows[-1].rpc_b)
            bad = progress.controls({rows[0][:4]: rows})
            self.assertNotIn(rows, bad)
            for i, fields in [(5, dict(rpc_a=2)), (6, dict(canonical_b=1)),
                              (-2, dict(canonical_a=1)), (-2, dict(canonical_b=0)),
                              (-1, dict(rpc_a=3-rows[-1].rpc_a))]:
                self.assertIn(changed(rows, i, **fields), bad)
        self.assertEqual((early[8].live_b, early[8].rpc_b), (2, 1))
        self.assertEqual((early[-1].rpc_b, late[-1].rpc_b), (2, 1))
        self.assertIn(changed(early, 8, rpc_b=2), progress.controls({early[0][:4]: early}))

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
