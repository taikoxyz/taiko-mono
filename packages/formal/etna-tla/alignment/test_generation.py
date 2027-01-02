import unittest

from generation import HEIGHTS, MODES, Bond, Decision, Row, actions, controls, merge, seat_slot


def sample(mode):
    cut = 127 if mode == 4 else 125 + mode
    bonds = []
    decisions = []
    for h in HEIGHTS:
        first = h == cut + 1
        bitmap = 8 * (h in (cut - 1, cut) or (mode != 4 and h == cut + 4))
        amount = 1000 if h == cut else 500 if first else 0
        total = 9500 if h <= cut else 11000 if mode == 1 and h >= 128 else 10500
        full = max(x for x in (121, cut + 1, 128) if x <= h)
        count = 2 if h == cut else bitmap // 8
        eff = 2000 if h < cut else 3000 if h == cut else 3500
        bonds.append(Bond(mode, h, int(h > cut), bitmap, amount, count, eff,
                          1, h, full, total, 0, 769))
        power = {9500: 200, 10500: 300, 11000: 350}[total]
        initial = 2 if cut == 127 and first else 1
        following = initial if first or not decisions else decisions[-1].queued
        signing = initial if first or not decisions else decisions[-1].following
        updates = 5 if following in (1, 2) else int(power != following)
        caches = (3, 2) if mode == 2 and h > cut else (1, 1)
        threshold = 10500 if mode == 2 and h > cut else 7000
        if mode == 4 and h > cut:
            threshold, power, updates, caches = 10501, 1, 2 if first else 0, (3, 3)
        start = first or h == 121
        gates = (0, 0, 1) if start else (4, 4, 4)
        decisions.append(Decision(mode, h, int(h > cut), bitmap, signing, following, power, updates,
                                  *caches, threshold, *gates, 0 if start else h-1,
                                  h+1 if h == cut else h, cut+1 if h > cut else 0))
    return bonds, decisions


class GenerationTest(unittest.TestCase):
    def test_join_requires_every_recovered_block_and_matching_header(self):
        for mode in MODES:
            bonds, decisions = sample(mode)
            rows = merge(bonds, decisions)
            self.assertEqual([r.step for r in rows], list(HEIGHTS))
            cut = HEIGHTS.index(127 if mode == 4 else 125 + mode)
            self.assertEqual(rows[0][13:20], (1, 1, 200, 5, 1, 1, 7000))
            self.assertEqual(rows[cut][13:20], (200, 200, 200, 0, 1, 1, 7000))
            initial = 2 if mode in (2, 4) else 1
            self.assertEqual(rows[cut+1].signing, initial)
            self.assertEqual(rows[cut+2].signing, initial)
            self.assertEqual(rows[cut+4].count, int(mode != 4))
            for bad in (decisions[1:], decisions[:-1], decisions + decisions[-1:]):
                with self.assertRaises(SystemExit):
                    merge(bonds, bad)
            for pos in (cut, cut+1):
                for field in Decision._fields[:4]:
                    wrong = list(decisions)
                    d = wrong[pos]
                    wrong[pos] = d._replace(**{field: getattr(d, field) ^ 1})
                    with self.assertRaises(SystemExit):
                        merge(bonds, wrong)

    def test_only_one_complete_contract_slot_is_accepted(self):
        line = "SLOT 0x" + "ad" * 32
        self.assertEqual(seat_slot([line]), line[5:])
        for bad in ([], [line, line], [line[:-1]], [line + "0"], [line[:-1] + "g"]):
            with self.assertRaises(SystemExit):
                seat_slot(bad)

    def test_driver_sends_only_inputs_and_controls_are_distinct(self):
        logs = {m: merge(*sample(m)) for m in MODES}
        self.assertEqual(len(Row._fields), 26)
        expected = [str(x) for rows in logs.values() for row in rows for x in row[:5]]
        self.assertEqual(actions(logs).split(","), expected)
        bad = controls(logs)
        self.assertEqual(len(set(bad)), len(bad))
        self.assertFalse(set(bad).intersection(logs.values()))
        self.assertTrue(any(r[6].bitmap == 8 and r[6].count == 0 and r[6].paid == 300
                            for r in bad))

    def test_mismatched_recovery_keys_are_replayed_for_both_initial_heights(self):
        rows = merge(*sample(2))
        first = HEIGHTS.index(128)
        bad = controls({2: rows})
        for step in (first, first+1):
            self.assertTrue(any(log[step].step == rows[step].step and log[step].signing == 1
                                for log in bad))
        self.assertTrue(any(log[-1].warm == 1 for log in bad))
        self.assertTrue(any(log[-1].cold == 3 for log in bad))

    def test_same_cut_distinguishes_stored_total_from_live_stake(self):
        self.assertIn(4, MODES)
        for mode, decision in [(2, (2, 2, 300, 5, 3, 2, 10500)), (4, (2, 2, 1, 2, 3, 3, 10501))]:
            rows = merge(*sample(mode))
            first = HEIGHTS.index(128)
            self.assertEqual((rows[first].total, rows[first].eff), (10500, 3500))
            self.assertEqual(rows[first][13:20], decision)
            self.assertEqual(rows[first+2].signing, rows[first].queued)
            bad = controls({mode: rows})
            self.assertNotIn(rows, bad)
            self.assertTrue(any(log[first+2].step == 130 and
                                log[first+2].signing == (1 if mode == 2 else 300) for log in bad))

    def test_file_history_is_separate_even_at_the_same_height(self):
        for mode, cut in enumerate((126, 127, 128, 127), 1):
            rows = merge(*sample(mode))
            k = HEIGHTS.index(cut)
            self.assertEqual(rows[0][20:], (0, 0, 1, 0, 121, 0))
            self.assertEqual(rows[k][20:], (4, 4, 4, cut-1, cut+1, 0))
            self.assertEqual(rows[k+1][20:], (0, 0, 1, 0, cut+1, cut+1))
            self.assertEqual(rows[k+2][20:], (4, 4, 4, cut+1, cut+2, cut+1))
            self.assertEqual(rows[-1].old, cut+1)
            bad = controls({mode: rows})
            self.assertTrue(any(log[0].catching == 1 for log in bad))
            self.assertTrue(any(log[k].after == cut for log in bad))
            self.assertTrue(any(log[k+1].before == cut+1 and log[k+1].ready == 2 for log in bad))
            self.assertTrue(any(log[-1].old == 132 for log in bad))
