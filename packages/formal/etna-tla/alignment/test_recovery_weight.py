"""One changed bond moves the same two available keys past two thirds."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import recovery_views as views
from test_view_votes import example, line, identifier


def two_voters():
    data = example()
    data["wait"] = None
    # H9 now has only C and D for the block. A and B can still precommit.
    data["decisions"][0][3:] = [12, 15]
    data["wal"][1][0][3] = identifier(None)
    return data


class WeightedVotes(unittest.TestCase):
    def test_quorum_depends_on_the_onchain_power(self):
        raw = line(two_voters())
        self.assertEqual(views.ballots(raw, 2, 2, heavy=3)[9], (6, 12, 3, 15, 12, 15))
        with self.assertRaises(SystemExit):
            views.ballots(raw, 2, 2, heavy=2)
        with self.assertRaises(SystemExit):
            views.ballots(raw, 2, 2)
        self.assertEqual(views.ballots(line(example()), 2, 2, heavy=2)[9][1], 14)

    def test_two_thirds_is_never_a_commit(self):
        # A real signed split preceded the release. Now make only one of
        # the two RPC versions invalid, with all four WALs still complete.
        for heavy, fixture, bad in ((2, example, 12), (3, two_voters, 7)):
            for side in (3, 4):
                data = fixture()
                data["decisions"][0][side] = bad
                with self.subTest(heavy=heavy, side=side), self.assertRaises(SystemExit):
                    views.ballots(line(data), 2, 2, heavy=heavy)

    def test_release_cannot_explain_an_earlier_vote(self):
        data = two_voters()
        for wrong in (data | {"wait": example()["wait"]}, example() | {"wait": None}):
            with self.assertRaises(SystemExit):
                views.ballots(line(wrong), 2, 2, heavy=3)
        data = example()
        data["wait"] = None
        with self.assertRaises(SystemExit):
            views.ballots(line(data), 2, 2, heavy=2)

    def test_validate_every_weighted_prevote_and_commit(self):
        for i, j in ((0, 0), (3, 1), (1, 1)):
            data = two_voters()
            data["wal"][i][j][3]["parts"]["total"] = 3
            with self.assertRaises(SystemExit):
                views.ballots(line(data), 2, 2, heavy=3)
        data = two_voters()
        data["decisions"][-1][3] |= 2
        data["wal"][1].append([11, 0, "precommit", identifier(11), 10])
        with self.assertRaises(SystemExit):
            views.ballots(line(data), 2, 2, heavy=3)


class WeightTrace(unittest.TestCase):
    def test_four_inputs_have_different_zero_and_one_replacement_shapes(self):
        import recovery_weight as runner
        logs = []
        for d in (2, 3):
            for fork in range(2):
                body = [0] * (len(runner.Row._fields) - 3)
                logs.append(tuple(runner.Row(d, fork, k, *body) for k in range(5 + 2*fork)))
        indexed = runner.index(logs)
        self.assertEqual(set(indexed), {(2, 0), (3, 0), (2, 1), (3, 1)})
        self.assertEqual(len(set(runner.controls(indexed))), 24 * (len(runner.Row._fields)-1))
        for bad in (logs[:3], logs + logs[:1], [logs[0][1:], *logs[1:]],
                    [logs[0][::-1], *logs[1:]], [logs[0]+logs[0][-1:], *logs[1:]]):
            with self.assertRaises(SystemExit):
                runner.index(bad)

    def test_slow_only_the_archived_initial_commit_interval(self):
        import recovery_weight as runner
        with TemporaryDirectory() as temp:
            fixture = Path(temp) / "sample.rs"
            old = "start_validators(tmp.path(), &apps, &key_dirs, &genesis.chain_id, 250)?"
            for raw in ("", old+old, old.replace("250", "300")):
                fixture.write_text(raw)
                with self.assertRaises(SystemExit):
                    runner.registration_window(fixture)
                self.assertEqual(fixture.read_text(), raw)
            fixture.write_text(old + " // 250")
            runner.registration_window(fixture)
            self.assertEqual(fixture.read_text(), old.replace("250", "2000") + " // 250")
            with self.assertRaises(SystemExit):
                runner.registration_window(fixture)
