"""Require the same old history, signing power and durable outcome on both paths."""

import unittest
from itertools import product
from unittest.mock import patch

import recovery_fresh as fresh
import recovery_rollover as rollover
import recovery_rounds as rounds
from check import changed


def sample(key):
    return tuple(rollover.Row(*key, 6, 37, 1, 1, 1, h, actor, 21, 7, 7, 7, 21, 21, 7,
                              0 if h == 127 else 7, int(h == key[3]), 3, 3,
                              7 if 126 <= key[3] <= h else 0, actor, 7, 7, 21, 21, 1,
                              h, min(h, 128), 0, 0,
                              *((7, actor, 7, 127, 127) if h == 131 else (0, 0, 0, 126, 126)),
                              0 if not 126 <= key[3] <= h else 127 if key[3] == 131 else 126)
                 for h, actor in enumerate((4, 1, 2, 4, 1), 127))


def prefix(key):
    old, branch = key[:2]
    if branch == 0:
        plan, kind, end = (old, 0, 0, 1, 0, 2), rounds.Row, 13
    else:
        plan, kind, end = (old, 1, 8, 10, 2 if branch == 1 else 0), fresh.Row, 16
    return tuple(kind(*plan, step, *([0] * (len(kind._fields) - len(plan) - 1)))
                 for step in range(1, end + 1))


class Rollover(unittest.TestCase):
    def setUp(self):
        self.logs = {k: sample(k) for k in rollover.GRID}
        self.parents = {k[:2]: prefix(k) for k in self.logs}

    def test_full_schedule_and_order(self):
        expected = set(product((0, 1), range(3), range(5), (0, 126, 127, 128, 129, 130, 131)))
        self.assertEqual(set(self.logs), expected)
        self.assertEqual(rollover.index(self.logs.values()), self.logs)
        rows = self.logs[0, 1, 3, 128]
        for bad in ((), (rows, rows), (rows[:-1],), (rows[::-1],), (changed(rows, 1, cut=126),),
                    (changed(rows, 0, height=126),)):
            with self.assertRaises(SystemExit):
                rollover.index([x for x in self.logs.values() if x != rows] + list(bad))

    def test_both_go_prefixes_and_startup_must_match(self):
        pairs = [(self.parents[k[:2]], rows) for k, rows in self.logs.items()]
        with patch.object(rollover, "replay", return_value=pairs) as run:
            self.assertEqual(rollover.observe("client", self.parents), self.logs)
            self.assertEqual(rollover.observe("client", self.parents, self.logs), self.logs)
            self.assertEqual([c.args[2] for c in run.call_args_list], [None, rollover.GRID])
            for branch in range(3):
                before, after = next(p for p in pairs if p[1][0].branch == branch)
                for bad in (before[:-1], changed(before, -1, ready=1),
                            changed(before, 1, r0_votes=1)):
                    run.return_value = [(bad, after), *(p for p in pairs if p[1] != after)]
                    with self.assertRaisesRegex(SystemExit, "prefix"):
                        rollover.observe("client", self.parents)

    def test_votes_updates_commits_and_reopen_are_independently_observable(self):
        rows = self.logs[0, 1, 0, 128]
        controls = list(rollover.controls({rows[0][:4]: rows}))
        self.assertEqual(len(controls), len(set(controls)))
        self.assertNotIn(rows, controls)
        for slot, field in ((0, "old_b"), (0, "pv2"), (0, "proposer"), (0, "exact_pv"),
                            (0, "exact_pc"), (1, "reopened"), (1, "saved"),
                            (2, "signers"), (2, "after"), (2, "processed"),
                            (1, "units"), (1, "remainder"), (1, "full"),
                            (3, "confirmed"), (3, "source"), (3, "full"), (3, "stamp"),
                            (4, "included"), (4, "blocked"), (4, "matched"), (4, "checkpoint"),
                            (4, "floor"), (4, "signers"), (4, "confirmed"), (4, "prepared"),
                            (4, "rechecked"), (4, "restarted"), (4, "reopened")):
            with self.subTest(slot=slot, field=field):
                self.assertIn(changed(rows, slot, **{field: getattr(rows[slot], field) ^ 1}), controls)

    def test_join_rejects_changed_old_data_and_agreement_at_the_wrong_height(self):
        k = (0, 1, 0, 128)
        parent = changed(self.parents[k[:2]], -1, generation=1, halted=7, ready=7,
                         disk=42, applied=6, el45=6, prevote_two_x=1)
        parents = {k[:2]: parent}
        rows = self.logs[k]
        base = (0, 1, 0, 0)
        logs = {base: self.logs[base], k: rows}
        rollover.check_join(logs, parents)
        for field in ("generation", "ready", "applied", "el45", "prevote_two_x"):
            with self.subTest(field=field), self.assertRaises(SystemExit):
                rollover.check_join(logs, {k[:2]: changed(parent, -1, **{field: 0})})
        for broken in (changed(rows, 0, old_a=1), changed(rows, 0, pv2=0),
                       changed(rows, 0, reopened=7), changed(rows, 1, restarted=0),
                       changed(rows, 1, saved=36, app_next=36),
                       changed(rows, 2, signers=36), changed(rows, 2, committed=6),
                       changed(rows, 3, confirmed=6), changed(rows, 3, prepared=2, proposer=2)):
            with self.assertRaises(SystemExit):
                rollover.check_join({**logs, k: broken}, parents)

    def test_successor_requires_a_wait_a_matching_landing_and_the_previous_votes(self):
        k = (0, 1, 0, 130)
        rows = self.logs[k]
        parents = {k[:2]: changed(self.parents[k[:2]], -1, generation=1, halted=7, ready=7,
                                  disk=42, applied=6, el45=6, prevote_two_x=1)}
        rollover.check_join({k: rows}, parents)
        for i, fields in ((3, dict(checkpoint=127)), (3, dict(floor=127)), (3, dict(blocked=4)),
                          (4, dict(included=3)), (4, dict(blocked=0)), (4, dict(blocked=4)),
                          (4, dict(matched=6)), (4, dict(checkpoint=126)), (4, dict(floor=126)),
                          (4, dict(confirmed=1)), (4, dict(signers=1))):
            with self.subTest(i=i, fields=fields), self.assertRaises(SystemExit):
                rollover.check_join({k: changed(rows, i, **fields)}, parents)

    def test_reopen_after_pruning_checks_a_different_record(self):
        key = (0, 1, 0, 131)
        parents = {key[:2]: changed(self.parents[key[:2]], -1, generation=1, halted=7, ready=7,
                                    disk=42, applied=6, el45=6, prevote_two_x=1)}
        runs = {k: rows for k, rows in self.logs.items() if k[:3] == key[:3]}
        rollover.check_join(runs, parents)
        for cut, at in ((0, 0), (126, 126), (130, 126), (131, 127)):
            k = (*key[:3], cut)
            rows = runs[k]
            self.assertEqual(rows[-1].rechecked, at)
            for bad in {0, 126, 127, 131} - {at}:
                with self.subTest(cut=cut, bad=bad), self.assertRaises(SystemExit):
                    rollover.check_join({k: changed(rows, 4, rechecked=bad)}, parents)
        for slot in (0, 1, 2, 3):
            with self.assertRaises(SystemExit):
                rollover.check_join({key: changed(runs[key], slot, rechecked=127)}, parents)

    def test_equal_total_power_cannot_hide_different_keys(self):
        k = (1, 2, 4, 129)
        rows = changed(self.logs[k], 2, signers=33, prevotes=5, precommits=5, seen=5)
        rows = changed(rows, 3, signers=36, prevotes=6, precommits=6, seen=6, confirmed=5)
        rows = changed(rows, 4, signers=36, prevotes=6, precommits=6, seen=6, confirmed=6)
        swapped = changed(rows, 2, signers=36, prevotes=6, precommits=6, seen=6)
        swapped = changed(swapped, 3, signers=33, prevotes=5, precommits=5, seen=5)
        controls = list(rollover.controls({k: rows}))
        self.assertIn(swapped, controls)
        self.assertIn(changed(rows, 4, signers=1, prevotes=1, precommits=1, seen=1,
                              proposer=1, prepared=1), controls)

    def test_forge_timeseries_keep_both_branches_at_reused_heights(self):
        base = "0x" + "ab" * 32
        data = "0x" + "00" * (258 * 32)
        tests = {
            f"test_rollover{mode}()": {
                "status": "Success",
                "decoded_logs": [
                    *(f"G0 {mode} {h} 1 {124 if h < 128 else 128} {base} {data}"
                      for h in range(124, 130)),
                    *(f"G1 {mode} {h} 1 {min(h, 128)} {base} {data}" for h in range(127, 132)),
                ],
            } for mode in range(5)
        }
        old, new = rollover.snapshots(tests)
        self.assertEqual([rows[3][:4] for rows in old], [(i, 127, 1, 124) for i in range(5)])
        self.assertEqual([rows[0][:4] for rows in new], [(i, 127, 1, 127) for i in range(5)])
        self.assertEqual([rows[-1][:4] for rows in new], [(i, 131, 1, 128) for i in range(5)])
        last = tests.pop("test_rollover4()")
        with self.assertRaises(SystemExit):
            rollover.snapshots(tests)
        rows = last["decoded_logs"]
        for damaged in (rows[:-1], rows[:5] + [rows[6], rows[5]] + rows[7:],
                        rows[:6] + [rows[7]] + rows[7:], rows[:-1] + [rows[-1][:-2]]):
            with self.assertRaises(SystemExit):
                rollover.snapshots({**tests, "test_rollover4()": dict(last, decoded_logs=damaged)})
