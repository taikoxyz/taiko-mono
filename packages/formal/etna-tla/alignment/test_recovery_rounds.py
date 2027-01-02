"""Keep the held round-zero vote, round-one lock and fork samples observable."""

import unittest
from types import SimpleNamespace
from unittest.mock import patch

import recovery_rounds as rounds
from check import changed


def sample(key):
    zeros = [0] * (len(rounds.Row._fields) - 7)
    return tuple(rounds.Row(*key, n, *zeros) for n in range(1, 12 if key[1] == 5 else 16))


class RecoveryRounds(unittest.TestCase):
    def test_grid_includes_both_unfinalized_tips_and_only_distinct_deliveries(self):
        expected = set()
        for old in (0, 1):
            for a in range(5):
                for b in range(5):
                    for c in range(1, 5):
                        for cut in range(min(a, b, c) + 1):
                            expected.add((old, a, b, c, 0, 2 * cut + 2))
                            if a >= 2:
                                expected.add((old, a, b, c, 1, 2 * cut + 2))
            for route in (0, 1):
                for after in (2, 4, 6, 8, 10):
                    expected.add((old, 5, 5, 5, route, after))
        self.assertEqual(rounds.GRID, expected)
        self.assertEqual(len(expected), 708)

    def test_inputs_only_and_full_native_logs(self):
        model = {k: sample(k) for k in rounds.GRID}
        early = {k for k in model if k[-1] == 2}
        late = model.keys() - early
        batches = [[model[k] for k in part] for part in (early, late)]
        with patch.object(rounds, "replay", side_effect=2 * batches) as run:
            self.assertEqual(rounds.observe("workspace"), model)
            self.assertEqual(rounds.observe("workspace", model), model)
            self.assertEqual([c.args[2] for c in run.call_args_list], [None, None, early, late])
            with self.assertRaises(SystemExit):
                rounds.observe("workspace", {})
            self.assertEqual(run.call_count, 4)

    def test_rejects_a_missing_poll_even_with_renumbered_steps(self):
        for key in ((0, 5, 5, 5, 1, 10), (1, 4, 3, 2, 0, 2)):
            others = [sample(k) for k in rounds.GRID if k != key]
            rows = sample(key)
            for wrong in ([], [rows, rows], [rows[:-1]], [rows[::-1]],
                          [rows + (rows[-1]._replace(step=len(rows) + 1),)],
                          [changed(rows, 3, old=1 - key[0])],
                          [rows[:4] + tuple(r._replace(step=r.step - 1) for r in rows[5:])]):
                with self.assertRaises(SystemExit):
                    rounds.index([*others, *wrong])

    def test_controls_cover_same_block_different_local_evidence(self):
        key = (0, 4, 4, 4, 1, 8)
        rows = sample(key)
        controls = list(rounds.controls({key: rows}))
        self.assertEqual(len(controls), len(set(controls)))
        for n, field in ((1, "latest"), (2, "depth"), (3, "generation"), (2, "lock0"),
                         (2, "r0_nil_commits"), (4, "pol0"), (4, "round1"),
                         (6, "processed1"), (6, "proposal1"), (6, "votes1"), (8, "lock1"),
                         (8, "valid0"), (8, "valid1"), (9, "depth"), (10, "saved_c"),
                         (10, "applied"), (11, "halted"),
                         (12, "el45"), (14, "pending"), (15, "disk")):
            with self.subTest(step=n, field=field):
                self.assertTrue(any(getattr(other[n - 1], field) != getattr(rows[n - 1], field)
                                    for other in controls if len(other) == len(rows)))
        self.assertIn(rows[:-1], controls)

    def test_join_preserves_the_selected_child_and_per_peer_old_heads(self):
        key = (1, 4, 3, 4, 1, 6)
        rows = sample(key)
        views = [(1, 0, 0, 1), (1, 0, 0, 1), (1, 1, 1, 0)]
        forks = {(2, 2, 2): [SimpleNamespace(era=e, depth=d, generation=g)
                            for e, d, g, _ in views]}
        samples = [views[0]] + 5 * [views[1]] + 9 * [views[2]]
        rows = tuple(r._replace(latest=e, depth=d, generation=g, unfinalized=u)
                     for r, (e, d, g, u) in zip(rows, samples))
        rows = changed(rows, 10, applied=5)
        rows = changed(rows, 11, el45=5)
        rows = changed(rows, 14, disk=43)
        homes = {5: tuple(r[-5:] for r in rows[11:])}
        rounds.check_join({key: rows}, forks, homes)
        for wrong in (changed(rows, 0, unfinalized=0), changed(rows, 1, depth=1),
                      changed(rows, 5, depth=1), changed(rows, 6, generation=0),
                      changed(rows, 10, applied=6),
                      changed(rows, 11, el45=6), changed(rows, 13, disk=43)):
            with self.assertRaises(SystemExit):
                rounds.check_join({key: wrong}, forks, homes)

    def test_confirming_after_the_vote_cannot_change_earlier_signatures(self):
        key = (0, 4, 4, 4, 0, 2)
        later = (*key[:-1], 6)
        base, variant = sample(key), sample(later)
        rounds.check_ballots({key: base, later: changed(variant, 4, generation=1)})
        for step, field in ((2, "lock0"), (6, "processed1"), (8, "valid1"),
                            (10, "saved_c"), (15, "disk")):
            with self.assertRaises(SystemExit):
                rounds.check_ballots({key: base, later: changed(variant, step - 1, **{field: 1})})
