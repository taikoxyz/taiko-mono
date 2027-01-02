"""The signing set changes at the second successor of the anchoring block."""

import unittest

from test_view_votes import example, identifier, line
import recovery_views as views


def evidence(kept):
    data = example()
    data["wait"] = None
    # Only C and D need to precommit at 9 and 10 with the active candidate.
    for item in data["decisions"][:2]:
        item[3:] = [12, 12]
    if kept:
        data["wait"] = [[0, 0, 0], [5, 5, 5]]
        data["decisions"][2][1] = 6
        for i in (0, 2, 3):
            for vote in data["wal"][i]:
                if vote[0] == 11:
                    vote[1] = 6
            data["wal"][i].append([11, 3, "prevote", identifier(None if i == 2 else 42), 10])
    else:
        data["decisions"][2][3:] = [12, 13]
        for vote in data["wal"][2]:
            if vote[0] == 11 and vote[2] == "prevote":
                vote[3] = identifier(None)
    return data


def read(data, kept):
    return views.ballots(line(data), 2, 0, heavy=3, fallback11=kept)


class ThresholdVotes(unittest.TestCase):
    def test_different_signers_after_the_same_candidate_commits(self):
        for kept in (True, False):
            rows = read(evidence(kept), kept)
            self.assertEqual([rows[h][4] for h in (9, 10, 11)], [12, 12, 13 if kept else 12])
            with self.assertRaises(SystemExit):
                read(evidence(kept), not kept)

    def test_two_candidate_keys_can_no_longer_commit_after_handover(self):
        for i in (3, 4):
            data = evidence(True)
            data["decisions"][-1][i] = 12
            with self.assertRaises(SystemExit):
                read(data, True)

    def test_only_a_signed_split_inside_all_three_windows_counts(self):
        for wait in (None, [[3]*3, [8]*3], [[0]*3, [5, 4, 6]], [[0]*3, [8]*3]):
            with self.assertRaises(SystemExit):
                read(evidence(True) | {"wait": wait}, True)
        data = evidence(True)
        data["wal"][2].pop()
        with self.assertRaises(SystemExit):
            read(data, True)

    def test_handover_excludes_stopped_and_delayed_voters(self):
        data = evidence(False)
        data["wal"][1].append([11, 0, "prevote", identifier(11), 10])
        with self.assertRaises(SystemExit):
            read(data, False)
        data = evidence(False)
        next(v for v in data["wal"][2] if v[0] == 11 and v[2] == "prevote")[3] = identifier(11)
        with self.assertRaises(SystemExit):
            read(data, False)

    def test_reject_invalid_threshold_power_and_mode(self):
        for args in ({"heavy": 2, "fallback11": True}, {"fallback11": False},
                     {"heavy": 3, "fallback11": 1}):
            with self.assertRaises(SystemExit):
                views.ballots(line(evidence(True)), 2, 0, **args)


class ThresholdDriver(unittest.TestCase):
    def test_require_each_complete_history_in_order(self):
        import recovery_threshold as threshold

        def history(mode, r):
            return tuple(threshold.Row(mode, r, step, *([0] * 17)) for step in range(7 + r))

        plans = [(m, r) for m in (1, 2, 3) for r in (0, 1)]
        histories = [history(*pair) for pair in plans]
        logs = threshold.index(histories)
        self.assertEqual(set(logs), set(plans))
        self.assertEqual(len(set(threshold.controls(logs))), 855)
        keep, replace = histories[:2]
        for bad in (keep[:-1], keep + keep[-1:], tuple(reversed(keep)), keep[:1] + replace[1:],
                    history(2, 0), history(4, 0)):
            with self.assertRaises(SystemExit):
                threshold.index([bad, *histories[1:]])

    def test_driven_input_contains_only_the_threshold_and_fork(self):
        import recovery_threshold as threshold
        from pathlib import Path
        from unittest.mock import patch

        sample = threshold.Sample(2, 1, 6, 15, 13, 2, 0, 0, 7, 7, 0, 11, 11, 11, 0, 0, 0, 0, 0)
        output = "ETNA-ROLES 2 1\n" + line(evidence(False))
        with patch.object(threshold, "run_case", return_value=output) as run, \
                patch.object(threshold, "parse", return_value=[(sample,)]) as parse:
            rows = threshold.observe(Path("."), "binary", {}, (2, 1), driven=True)
            self.assertEqual(rows[0].prevotes11, 12)
            self.assertEqual(run.call_args.args[3:], ("views::threshold::driven", "ETNA_JOINT_INPUTS", [2, 1]))
            with self.assertRaises(SystemExit):
                threshold.observe(Path("."), "binary", {}, (2, 1))
            for bad in (sample._replace(mode=1), sample._replace(replace=0)):
                parse.return_value = [(sample, bad)]
                with self.assertRaises(SystemExit):
                    threshold.observe(Path("."), "binary", {}, (2, 1), driven=True)

    def test_only_a_retained_increase_or_forced_fallback_changes_votes(self):
        import recovery_threshold as threshold
        from pathlib import Path
        from unittest.mock import patch

        for mode in (1, 2, 3):
            for replace in (0, 1):
                plan = mode, replace
                fallback = plan in {(2, 0), (3, 0)}
                sample = threshold.Sample(*plan, *([0] * 9), 11, *([0] * 7))
                with patch.object(threshold, "parse", return_value=[(sample,)]), \
                        patch.object(threshold, "run_case") as run:
                    run.return_value = "ETNA-ROLES 2 1\n" + line(evidence(fallback))
                    rows = threshold.observe(Path("."), "binary", {}, plan, driven=True)
                    self.assertEqual(rows[0].prevotes11, 13 if fallback else 12)
                    run.return_value = "ETNA-ROLES 2 1\n" + line(evidence(not fallback))
                    with self.assertRaises(SystemExit):
                        threshold.observe(Path("."), "binary", {}, plan, driven=True)
