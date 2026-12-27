"""Check retry input isolation and matching of contract and client observations."""

import unittest

import retry


class RetryTests(unittest.TestCase):
    @staticmethod
    def rows():
        # H256 rolled back a payout, and H257 used a new parent vote.
        return (
            retry.Row(42, 255, 1, 0, 1, 29, 1620, 1, 255, 128, 8000, 380, 2000, 2000, 2000, 0),
            retry.Row(42, 256, 1, 1, 1, 29, 1620, 1, 255, 128, 8000, 380, 2000, 2000, 0, 6),
            retry.Row(42, 257, 0, 0, 0, 0, 1620, 1, 257, 257, 7620, 380, 2000, 0, 1620, 6),
        )

    def test_pass_only_parent_miss_and_payout_schedule(self):
        rows = self.rows()
        self.assertEqual(retry.actions({42: rows}), "42,255,1,0,42,256,1,1,42,257,0,0")
        altered = tuple(r._replace(snapshot=0, count=0, queued=0, total=0) for r in rows)
        self.assertEqual(retry.actions({42: altered}), retry.actions({42: rows}))

    def test_pair_only_matching_heights_and_snapshot_readbacks(self):
        rows = self.rows()
        bonds = tuple(retry.Bond(*r[:12]) for r in rows)
        sets = tuple(retry.Sets(r.mode, r.step, 1-r.failed, r.snapshot, r.full, r.total,
                                r.signing, r.following, r.queued, r.updates) for r in rows)
        self.assertEqual(retry.merge(bonds, sets), rows)
        for bad in (sets[::-1], sets[:-1], sets + sets[-1:]):
            with self.assertRaises(SystemExit):
                retry.merge(bonds, bad)
        for field in ("mode", "step", "success", "snapshot", "full", "total"):
            mismatch = sets[1]._replace(**{field: getattr(sets[1], field) ^ 1})
            with self.subTest(field=field), self.assertRaises(SystemExit):
                retry.merge(bonds, (sets[0], mismatch, sets[2]))
