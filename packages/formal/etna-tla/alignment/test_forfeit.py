"""Keep the owner call inputs independent of the bond and committee observations."""

import unittest

import forfeit


class ForfeitTests(unittest.TestCase):
    @staticmethod
    def rows():
        # Expired at 255, accepted at 256 after the store, then already forfeited.
        return (
            forfeit.Row(49, 255, 3, 3, 0, 0, 1, 2000, 0, 769, 255, 128, 8000, 2000, 2000, 2000, 0),
            forfeit.Row(49, 256, 1, 1, 1, 256, 0, 1800, 200, 0, 256, 256, 8000, 2000, 2000, 2000, 0),
            forfeit.Row(49, 257, 1, 2, 1, 256, 0, 1800, 200, 0, 257, 256, 8000, 2000, 2000, 2000, 0),
        )

    def test_only_owner_inputs_cross_from_the_model(self):
        rows = self.rows()
        self.assertEqual(forfeit.actions({49: rows}), "49,255,3,49,256,1,49,257,1")
        changed = tuple(row._replace(**{key: 99 for key in row._fields[3:]}) for row in rows)
        self.assertEqual(forfeit.actions({49: changed}), forfeit.actions({49: rows}))

    def test_rejected_owner_calls_keep_the_successful_block_start(self):
        rows = self.rows()
        bonds = tuple(forfeit.Bond(*row[:13]) for row in rows)
        sets = tuple(forfeit.Sets(r.mode, r.step, 1, r.snapshot, r.full, r.total,
                                  r.signing, r.following, r.queued, r.updates) for r in rows)
        self.assertEqual(forfeit.merge(bonds, sets), rows)
        for wrong in (sets[::-1], sets[:-1], sets + sets[-1:]):
            with self.assertRaises(SystemExit):
                forfeit.merge(bonds, wrong)
        for field in ("mode", "step", "success", "snapshot", "full", "total"):
            first = sets[0]._replace(**{field: getattr(sets[0], field) ^ 1})
            with self.subTest(field=field), self.assertRaises(SystemExit):
                forfeit.merge(bonds, (first, *sets[1:]))
