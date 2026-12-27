"""Check the join between the two apps, scheduled signatures and contract storage."""

import unittest

import roster_wire as wire


def ledgers():
    result = []
    for mode in range(1, 7):
        profile = (mode + 1) // 2
        steps = [(h, 0) for h in range(127, 132)]
        if profile < 3:
            steps.append((131, profile))
        if mode % 2 == 0:
            steps.append((132, int(mode == 2)))
        rows = []
        for height, bitmap in steps:
            # The harness can identify each selected branch by eff.
            payload = [mode, height, bitmap, min(height, 128),
                       1, 257, 0, 1000 * mode + bitmap, 0, 0, 0, 0, 0,
                       height, 0 if height == 127 else (3 + (mode - 1) % 2) * 10**9]
            rows.append(wire.Raw(*payload, *([0] * 256)))
        result.append(tuple(rows))
    return result


class TestRosterWire(unittest.TestCase):
    def test_prefix_and_selected_parent_sibling_have_the_same_identity(self):
        ledger = wire.index_stores(ledgers())
        self.assertEqual(len(ledger), 37)
        for bitmap in (0, 2):
            # A is at 130 until the final observation, including B's Commit.
            prefix = (2, 3, 4, 2)
            b = wire.Vote(*prefix, 7, 2, 1, 0, 1, bitmap, 3, 3, 131, 130, 3, 1, 0)
            a = b._replace(event=8, a_applied=131, child_a=2)
            self.assertEqual(wire.join(ledger, b).eff, 4000)
            self.assertEqual(wire.join(ledger, a).eff, 4000 + bitmap)
            with self.assertRaises(SystemExit):
                wire.join(ledger, a._replace(miss=1))
            with self.assertRaises(SystemExit):
                wire.join(ledger, a._replace(profile=3, miss=1))

    def test_reject_duplicate_missing_extra_or_mislabeled_storage(self):
        data = ledgers()
        for bad in (data[1:], data + [data[0]], [data[0][:-1], *data[1:]]):
            with self.assertRaises(SystemExit):
                wire.index_stores(bad)
        for fields in ({"mode": 3}, {"height": 130}, {"bitmap": 2}, {"snap": 130},
                       {"total": 3000000001}):
            with self.subTest(fields=fields), self.assertRaises(SystemExit):
                last = data[0][-1]._replace(**fields)
                wire.index_stores([(*data[0][:-1], last), *data[1:]])

    def test_serialize_all_slot_words_in_order_at_full_width(self):
        row = ledgers()[0][1]._replace(w0=0x81, w255=2**256 - 1)
        args = wire.storage(row)
        self.assertEqual(args[:4], (1, 128, 0, (1, 257, 0)))
        self.assertEqual(len(args[4]), 258 * 64)
        words = [int(args[4][i:i + 64], 16) for i in range(0, len(args[4]), 64)]
        self.assertEqual(words, [128, 3000000000, 129, *([0] * 254), 2**256 - 1])

    def test_preserve_observed_counter_after_seat_release(self):
        stores = wire.index_stores(ledgers())
        branch = (4, 131, 2)
        stores[branch] = stores[branch]._replace(word_a=0, count_a=7)
        vote = wire.Vote(2, 3, 4, 2, 8, 2, 1, 0, 1, 2, 3, 3, 131, 131, 3, 1, 2)
        self.assertEqual(wire.join(stores, vote).count_a, 7)
