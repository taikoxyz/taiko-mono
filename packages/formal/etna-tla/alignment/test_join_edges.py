"""Checks for projection loss and accidental agreement on terminal observations."""

import unittest
from unittest.mock import patch

from join_edges import (
    STARTS, Row, actions, check_reached, client_paths, compare_paths, controls, followups,
    index, model_paths, pair_inputs, pair_plans, playback, prefix_tree, relation,
)


START = Row(1, 8, 100, 100, 100, 6, 6, 8, 0, 0, 0, 0, 8, 0)
COMMIT = START._replace(step=2, head=7)
POLL = COMMIT._replace(step=3, phase=1, target=8, pin=100, record=1)
KEY = (8, 100, 1)


class EdgeTest(unittest.TestCase):
    def test_repeats_and_intermediate_rows_are_retained(self):
        graph = {(START, START), (START._replace(step=2), COMMIT),
                 (COMMIT._replace(step=3), POLL), (POLL, POLL)}
        plans = model_paths(graph)
        self.assertEqual(plans[KEY + (2, 3, 3)], (START, COMMIT, POLL, POLL))
        self.assertEqual(relation(plans), graph)

    def test_alternate_results_for_the_same_state_and_input_are_rejected(self):
        with self.assertRaisesRegex(SystemExit, "ambiguous"):
            model_paths({(START, START), (START._replace(step=2), COMMIT),
                         (START._replace(step=2), COMMIT._replace(published=0))})

    def test_unreachable_edges_are_rejected(self):
        with self.assertRaisesRegex(SystemExit, "unreachable"):
            model_paths({(START, START), (POLL, POLL)})

    def test_missing_duplicate_and_extra_prefixes_are_rejected(self):
        for logs in ([], [(START,), (START,)], [(START, COMMIT)]):
            with self.subTest(logs=logs), self.assertRaises(SystemExit):
                index(logs, {KEY})

    def test_client_replay_requires_the_whole_prefix(self):
        def read(keys):
            return {k: (START,) if k == KEY else (START._replace(phase=2), COMMIT) for k in keys}

        with self.assertRaisesRegex(SystemExit, "prefix"):
            client_paths(read, starts={KEY})

    def test_client_actions_follow_observed_cache_and_clock(self):
        ready = POLL._replace(head=8, phase=2)
        self.assertEqual(set(actions(ready)), {2, 3, 5, 6, 11})
        self.assertEqual(set(actions(ready._replace(paused=1))), {2, 5, 8, 11})
        newer = ready._replace(final=101)
        self.assertEqual(set(actions(newer)), {2, 3, 4, 6, 11})
        repeated = newer._replace(base=10, target=10, head=10)
        self.assertEqual(set(actions(repeated)), {3, 6, 11})

    def test_tree_checks_an_interior_change_before_identical_endpoints(self):
        altered = (START, COMMIT._replace(phase=2), POLL)
        children, nodes = prefix_tree([(START, COMMIT), (START, COMMIT, POLL), altered])
        self.assertEqual(len(nodes), 5)
        self.assertEqual(children[0], [(1, START)])
        self.assertEqual(children[1], [(2, COMMIT), (4, altered[1])])
        self.assertEqual(children[2], [(3, POLL)])
        self.assertEqual(children[4], [(5, POLL)])
        reached = {(trace[-1]._replace(step=i),) for i, trace in nodes.items()}
        check_reached(nodes, reached)
        reached.remove((POLL._replace(step=5),))
        with self.assertRaisesRegex(SystemExit, "unreachable prefix"):
            check_reached(nodes, reached)

    def test_projection_does_not_hide_interior_changes(self):
        original = {KEY + (2, 3, 3): (START, COMMIT, POLL, POLL)}
        altered = {KEY + (2, 3, 3): (START, COMMIT._replace(published=0), POLL, POLL)}
        self.assertEqual(relation(original), relation(altered))
        with self.assertRaisesRegex(SystemExit, "Prefix"):
            compare_paths(original, altered)

    def test_wrong_outcomes_are_real_rows_for_the_same_input_under_another_prefix(self):
        again = COMMIT._replace(head=8)
        paths = {(START,), (START, COMMIT), (START, COMMIT, again)}
        bad = controls(paths)
        self.assertEqual(bad, {(START, again), (START, COMMIT, COMMIT)})
        with self.assertRaisesRegex(SystemExit, "Unexpected prefix"):
            check_reached({}, {(COMMIT,)})

    def test_state_or_step_changes_do_not_alias_a_prefix(self):
        for trace in ((START, COMMIT._replace(initial=101)), (START, POLL)):
            with self.subTest(trace=trace), self.assertRaises(SystemExit):
                index([trace], {KEY + (2,)})
        with self.assertRaisesRegex(SystemExit, "labels"):
            model_paths({(START, START), (START._replace(step=2), POLL)})

    def test_probe_follows_both_arrivals_and_keeps_expiry_separate_from_poll(self):
        ready = POLL._replace(head=8, phase=2)
        paused = ready._replace(step=6, paused=1)
        across = paused._replace(step=2, head=9)
        reopened = START._replace(step=11, head=9, published=0)
        paths = {
            (8, 100, 1, 6): (START, paused),
            (8, 100, 1, 6, 2): (START, paused, across),
            (8, 100, 1, 6, 2, 8): (START, paused, across, across._replace(step=8, paused=0)),
            (8, 100, 1, 11): (START, reopened),
        }
        edges = set()
        for row in (paused, across):
            expiry = row._replace(step=8, paused=0)
            poll = expiry._replace(step=3)
            edges.update({(row._replace(step=8), expiry), (poll, poll)})
        edges.add((reopened._replace(step=3), ready._replace(head=9, published=0)))
        probes = followups(paths, edges)
        self.assertEqual(set(probes), {KEY + (6, 8), KEY + (6, 8, 3), KEY + (6, 2, 8, 3),
                                       KEY + (11, 3)})
        self.assertEqual(probes[KEY + (6, 2, 8, 3)][-1].head, 9)
        with self.assertRaisesRegex(SystemExit, "continuation"):
            followups(paths, set())

    def test_unready_failure_is_followed_by_a_poll_without_advancing_time(self):
        missing = POLL._replace(step=4, record=0)
        for prefix in ((START,), (START, COMMIT, POLL), (START, COMMIT, missing)):
            with self.subTest(prefix=prefix):
                source = prefix[-1]
                self.assertIn(6, actions(source))
                failed = source._replace(step=6)
                self.assertIn(3, actions(failed))
                self.assertNotIn(8, actions(failed))
                success = source._replace(step=3, phase=1, target=8, pin=100, record=1)
                key = (8, 100, *(row.step for row in prefix), 6)
                edges = {(failed._replace(step=3), success)}
                probes = followups({key: (*prefix, failed)}, edges)
                self.assertEqual(probes, {key + (3,): (*prefix, failed, success)})

    def test_pairs_preserve_stutters_and_repeated_reopen_inputs(self):
        failed = START._replace(step=6)
        reset = START._replace(step=11)
        edges = {(row, row) for row in (START, failed, reset)}
        paths = model_paths(edges)
        self.assertEqual(relation(paths), edges)
        self.assertEqual(len(pair_inputs(paths)), 2)
        extra = pair_plans(paths, edges)
        missing = {(*KEY, x, y) for x in (6, 11) for y in (6, 11)}
        self.assertEqual(extra.keys() - paths.keys(), missing)
        self.assertEqual(extra[(*KEY, 11, 11)], (START, reset, reset))
        self.assertEqual(len(pair_inputs({**paths, **extra})), 6)
        self.assertEqual(len(extra), 6)

    def test_pairs_do_not_mix_sources_with_the_same_post_state(self):
        commit_input = START._replace(step=2)
        fresh = COMMIT._replace(step=11, published=0)
        again = fresh._replace(step=6)
        edges = {(START, START), (commit_input, COMMIT), (COMMIT._replace(step=11), fresh),
                 (fresh, fresh), (again, again)}
        paths = model_paths(edges)
        extra = pair_plans(paths, edges)
        self.assertIn(KEY + (2, 11, 11, 6), extra)
        self.assertIn(KEY + (2, 11, 6, 11), extra)
        self.assertEqual(extra[KEY + (2, 11, 6)], paths[KEY + (2, 11, 6)])
        with self.assertRaisesRegex(SystemExit, "source"):
            pair_plans({KEY: (START,)}, edges)

    def test_playback_checks_even_the_last_starting_input(self):
        starts = [(START._replace(base=base, initial=pin, session=pin, final=pin),)
                  for base, pin, step in sorted(STARTS)]
        with self.assertRaisesRegex(SystemExit, "starting inputs"):
            playback(None, starts[:-1])
        replies = [{trace} for trace in starts[:-1]] + [set()]
        with patch("join_edges.tlc", side_effect=replies) as run:
            with self.assertRaisesRegex(SystemExit, "unreachable prefix"):
                playback(None, starts)
            self.assertEqual(run.call_count, 4)

    def test_pairs_probe_both_histories_of_a_reopened_app(self):
        failed = START._replace(step=6)
        reset = START._replace(step=11)
        edges = {(row, row) for row in (START, failed, reset)}
        first = model_paths(edges)
        other = {KEY + (6, 11): (START, failed, reset)}
        expected = pair_plans({**first, **other}, edges)
        # A failure before reopen can leave the visible row unchanged.
        # Both incoming routes must actually execute the next failure.
        self.assertIn(KEY + (11, 6), expected)
        self.assertIn(KEY + (6, 11, 6), expected)
        self.assertEqual(len(expected), 8)
        self.assertEqual(len(pair_inputs(expected)), 6)

    def test_replay_checks_ancestors_and_rejects_substitutions_across_splits(self):
        roots = [(START._replace(base=base, initial=pin, session=pin, final=pin),)
                 for base, pin, step in sorted(STARTS)]
        left = START._replace(step=6)
        right = COMMIT._replace(step=6)
        paths = [*roots, (START, left), (START, COMMIT), (START, COMMIT, right),
                 (START, left, COMMIT._replace(published=0))]

        def accept_all(jar, name, data, **kwargs):
            children, = data
            self.assertEqual(children[0], [(1, START)])
            return {(row._replace(step=i),) for branch in children for i, row in branch}

        # The second tree contains a wrong Commit and its already checked parent.
        for result, message in ((set(), "unreachable prefix"), (None, "Unexpected prefix")):
            def replay(jar, name, data, **kwargs):
                reached = accept_all(jar, name, data)
                if len(reached) == 1 or result is None:
                    return reached
                return result

            with patch("join_edges.tlc", side_effect=replay) as run:
                with self.assertRaisesRegex(SystemExit, message):
                    playback(None, paths, limit=1)
                self.assertEqual(run.call_count, 2)
