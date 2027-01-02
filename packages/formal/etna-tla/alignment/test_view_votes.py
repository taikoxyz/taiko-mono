"""Votes from the four WALs must account for both versions of each commit."""

from copy import deepcopy
import json
import unittest

from recovery_views import ballots


def identifier(h, total=1, root=0xCD):
    if h is None:
        return {"hash": "", "parts": {"total": 0, "hash": ""}}
    return {"hash": f"{h:064X}", "parts": {"total": total, "hash": f"{root:064X}"}}


def example():
    # Physical peers C, B, A, D. A votes nil at 9 but still precommits.
    data = {"wait": [[0]*4, [5]*4], "decisions": [], "wal": [[], [], [], []]}
    for h, yes, carried in ((9, 14, 15), (10, 14, 14), (11, 13, 13)):
        r = 6 if h == 9 else 0
        data["decisions"].append([h, r, identifier(h), yes, carried])
        for i, role in enumerate((4, 2, 1, 8)):
            for kind, mask in (("prevote", yes), ("precommit", carried)):
                if mask & role or h == 9:
                    data["wal"][i].append([h, r, kind, identifier(h if role & mask else None), h-1])
            if h == 9:
                data["wal"][i].append([9, 3, "prevote", identifier(42 if role >= 4 else None), 8])
    return data


def line(data):
    return f"ETNA-BALLOTS {json.dumps(data)}\n"


class BallotTests(unittest.TestCase):
    def test_a_nil_prevote_can_precede_a_block_precommit(self):
        data = example()
        result = ballots(line(data), 2, 2)
        self.assertEqual(result[9], (6, 14, 1, 15, 14, 15))
        self.assertEqual(result[10], (0, 14, 0, 14, 14, 14))
        self.assertEqual(result[11], (0, 13, 0, 13, 13, 13))
        data["wait"] = None
        data["decisions"][0][-2:] = [7, 11]
        self.assertEqual(ballots(line(data), 2, 1)[9][-2:], (7, 11))

    def test_late_write_is_not_a_vote_for_the_following_height(self):
        data = example()
        data["wal"][2].append([10, 0, "precommit", identifier(None), 10])
        self.assertEqual(ballots(line(data), 2, 2)[10], (0, 14, 0, 14, 14, 14))
        for wrong in (8, 11, 9.0):
            data["wal"][2][-1][-1] = wrong
            with self.assertRaises(SystemExit):
                ballots(line(data), 2, 2)

    def test_distinguish_absence_from_a_signed_nil(self):
        data = example()
        data["wal"][2].pop(0)
        self.assertEqual(ballots(line(data), 2, 2)[9][2], 0)

    def test_require_every_vote_carried_or_seen_in_the_right_round(self):
        original = example()
        for i, votes in enumerate(original["wal"]):
            for j, (h, r, kind, block, after) in enumerate(votes):
                if h == 9 and r == 6 and not block["hash"]:
                    continue
                for replacement in ([h, r+1, kind, block, after], [h, r, kind, identifier(0xBB), after]):
                    data = deepcopy(original)
                    data["wal"][i][j] = replacement
                    with self.subTest(i=i, j=j, wrong=replacement), self.assertRaises(SystemExit):
                        ballots(line(data), 2, 2)

    def test_same_hash_different_part_set_is_a_different_proposal(self):
        # Alter a split prevote, a decision prevote, a precommit or the RPC commit alone.
        for action in ("split", "yes", "signed", "commit"):
            for field, value in (("total", 2), ("hash", "B"*64)):
                data = example()
                block = {"split": data["wal"][0][2][3],
                         "yes": data["wal"][0][0][3],
                         "signed": data["wal"][0][1][3],
                         "commit": data["decisions"][0][2]}[action]
                block["parts"][field] = value
                with self.subTest(action=action, field=field), self.assertRaises(SystemExit):
                    ballots(line(data), 2, 2)

    def test_only_the_zero_block_id_means_nil(self):
        for invalid in ("", None, {}, identifier(9)["hash"], identifier(9, total=0),
                        identifier(9, total=True), identifier(9, total=1 << 32),
                        {"hash": "", "parts": identifier(9)["parts"]},
                        {"hash": "", "parts": {"total": False, "hash": ""}}):
            data = example()
            data["wal"][2][0][3] = invalid
            with self.subTest(invalid=invalid), self.assertRaises(SystemExit):
                ballots(line(data), 2, 2)

    def test_require_an_interior_round_on_every_peer(self):
        data = example()
        data["decisions"][0][1] = 10
        for votes in data["wal"]:
            for vote in votes:
                if vote[0] == 9:
                    vote[1] = 5 if vote[1] == 3 else 10
        data["wait"] = [[0]*4, [10]*4]
        self.assertEqual(ballots(line(data), 2, 2)[9][0], 10)
        for peer in range(4):
            for end in (0, 1):
                wrong = deepcopy(data)
                wrong["wait"][end][peer] = 5
                with self.subTest(peer=peer, end=end), self.assertRaises(SystemExit):
                    ballots(line(wrong), 2, 2)

    def test_require_a_split_after_refresh_and_before_release(self):
        # A single validator already in round 3 at the first sample, or
        # still there at the second sample, removes the common interval.
        for interval in (None, [0, 5], [[0]*3, [5]*4], [[0]*4, [5]*3],
                         [[0, 0, 3, 0], [8]*4], [[0]*4, [6, 3, 6, 6]],
                         [[0]*4, [7]*4], [[2]*4, [5]*4], [[0]*4, [5.0]*4]):
            data = example()
            data["wait"] = interval
            with self.subTest(interval=interval), self.assertRaises(SystemExit):
                ballots(line(data), 2, 2)
        with self.assertRaises(SystemExit):
            ballots(line(example()), 2, 1)

    def test_reject_missing_duplicate_or_misassigned_evidence(self):
        text = line(example())
        for wrong in ("", text+text, "ETNA-BALLOTS {", line({"wal": []})):
            with self.subTest(wrong=wrong), self.assertRaises(SystemExit):
                ballots(wrong, 2, 2)
        with self.assertRaises(SystemExit):
            ballots(text, 1, 2)
        for invalid in ([9, 6, identifier(0), 14, 15], [10, 0, identifier(0), 14, 14],
                        [9, 6, identifier(9), 14, 12], [9, 6, identifier(9), 16, 15]):
            data = example()
            data["decisions"][0] = invalid
            with self.subTest(invalid=invalid), self.assertRaises(SystemExit):
                ballots(line(data), 2, 2)
        for field in ("wal", "decisions"):
            data = example()
            data[field].pop()
            with self.assertRaises(SystemExit):
                ballots(line(data), 2, 2)
        data = example()
        data["wal"][3].append(data["wal"][3][0])
        with self.assertRaises(SystemExit):
            ballots(line(data), 2, 2)
