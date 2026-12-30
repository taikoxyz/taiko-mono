"""Require complete barrier observations and distinct power and delivery controls."""

import unittest

import recovery_quorum as quorum
from check import changed


def sample(plan):
    end = 8 if plan[1] == 4 else 12
    zeros = [0] * (len(quorum.Row._fields) - len(plan) - 1)
    return tuple(quorum.Row(*plan, step, *zeros) for step in range(1, end + 1))


class RecoveryQuorum(unittest.TestCase):
    def test_all_poll_cuts_and_only_applicable_delivery_pairs(self):
        for profile in (1, 2):
            plans = {p[1:] for p in quorum.GRID if p[0] == profile and p[4] < 2}
            self.assertEqual(len(plans), 93)
            self.assertIn((4, 4, 4, 0), plans)
            self.assertEqual({(a, b, c) for a, b, c, hold in plans if hold == 0 and a != 4},
                             {(a, b, c) for a in range(1, 4) for b in range(4) for c in range(4)})
            for *cuts, hold in plans:
                self.assertEqual((*cuts, 1) in plans, bool(set(cuts) & {1, 2}))
            directed = {p[1:] for p in quorum.GRID if p[0] == profile and 2 <= p[4] <= 4}
            self.assertEqual(directed, {(a, b, c, route)
                                        for b in (2, 3) for c in (2, 3)
                                        for a, route in ((2, 2), (3, 2), (3, 3), (3, 4))})
            orders = {p[1:] for p in quorum.GRID if p[0] == profile and p[4] >= 5}
            self.assertEqual(orders, {(a, b, c, order)
                                      for a in (2, 3) for b in (2, 3) for c in (2, 3)
                                      for order in range(5, 10)})
        self.assertEqual(len(quorum.GRID), 298)

    def test_first_quorum_controls_keep_the_block_and_a_valid_signer_set(self):
        for route, b, c in ((0, 7, 7), (6, 7, 6), (8, 6, 7), (9, 6, 6)):
            plan = (2, 3, 3, 3, route)
            source = sample(plan)
            rows = source[:6] + tuple(row._replace(applied=7, shared_commits=7, commit_qc=1,
                                                  saved_a=7, saved_b=b, saved_c=c)
                                      for row in source[6:])
            different = rows[:6] + tuple(row._replace(saved_b=b ^ 1, saved_c=c ^ 1)
                                         for row in rows[6:])
            self.assertIn(different, list(quorum.controls({plan: rows})))

    def test_recovery_requires_all_renumbered_steps_through_the_first_new_commit(self):
        plan = (2, 3, 2, 2, 0)
        rows = sample(plan)
        other = [sample(k) for k in quorum.GRID if k != plan]
        self.assertEqual(quorum.index([*other, rows])[plan], rows)
        for bad in ([], [rows, rows], [rows[::-1]], [rows[:8]], [rows[:-1]], [rows + rows[-1:]],
                    [changed(rows, 1, route=1)], [rows[:5] + rows[6:7] + rows[6:]]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                quorum.index([*other, *bad])
        stable = (2, 4, 4, 4, 0)
        other = [sample(k) for k in quorum.GRID if k != stable]
        with self.assertRaises(SystemExit):
            quorum.index([*other, sample(stable) + (sample(stable)[-1]._replace(step=9),)])

    def test_cut_inputs_alone_cross_the_process_boundary(self):
        from unittest.mock import patch
        rows = {k: sample(k) for k in quorum.GRID}
        with patch.object(quorum, "replay", return_value=rows.values()) as run:
            self.assertEqual(quorum.observe("stage"), rows)
            self.assertIsNone(run.call_args.args[-1])
            self.assertEqual(quorum.observe("stage", rows), rows)
            self.assertEqual(set(run.call_args.args[-1]), quorum.GRID)
            with self.assertRaises(SystemExit):
                quorum.observe("stage", {})
            self.assertEqual(run.call_count, 2)

    def test_controls_separate_support_from_delivery_and_execution(self):
        plan = (2, 3, 2, 2, 0)
        rows = sample(plan)
        # B and C stop with their precommits in flight. Only A applies.
        rows = rows[:6] + tuple(row._replace(halted=6 if row.step == 7 else 7, applied=1,
                                             shared_commits=7, commit_qc=1) for row in rows[6:])
        bad = list(quorum.controls({plan: rows}))
        self.assertEqual(len(bad), len(set(bad)))
        self.assertNotIn(rows, bad)
        for key in ("halted", "prevotes", "shared_votes", "vote_qc",
                    "precommits", "shared_commits", "commit_qc", "applied", "a_votes",
                    "a_commits", "a_nil", "saved_a", "saved_b", "saved_c", "disk",
                    "ready", "el45", "el43", "pending"):
            self.assertTrue(any(any(getattr(a, key) != getattr(b, key)
                                    for a, b in zip(path, rows)) for path in bad if len(path) == 12), key)
        for key in ("shared_commits", "commit_qc", "applied"):
            self.assertIn(changed(rows, 6, **{key: getattr(rows[6], key) ^ 1}), bad)
        self.assertIn(changed(rows, 6, applied=2), bad)
        self.assertIn(rows[:-1], bad)
        self.assertIn(changed(rows, 8, el45=1), bad)
        self.assertIn(changed(rows, 10, disk=43), bad)
        self.assertIn(changed(rows, 11, disk=42), bad)
