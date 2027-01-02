"""A poll, a save and the actual restart are separate observations."""

import unittest

import sensitivity


class PromotionTest(unittest.TestCase):
    def test_inputs_separate_signal_from_restart(self):
        self.assertIn("PromotionTrace", sensitivity.BASELINES)
        import promotion

        for inputs, pairs in [
            (promotion.DRIVEN, {(7, 7), (7, 11)}),
            (promotion.NATIVE, {(7, 7), (7, 12), (1001, 1001), (1001, 1006)}),
        ]:
            self.assertEqual(inputs, {
                (a, b, poll, cut) for a, b in pairs
                for poll, cut in ((4, 4), (4, 5), (5, 5))
            })

    def setUp(self):
        # Ready observer with an unowned pending vote at seven. The launcher
        # can run its second check while CometBFT state is still zero.
        self.rows = [
            (1, 6, 0, 0, 1, 0, 0),
            (2, 6, 7, 0, 1, 0, 0),
            (3, 6, 7, 0, 1, 0, 0),
            (4, 7, 7, 0, 0, 0, 0),
            (6, 7, 7, 0, 2, 0, 0),
            (7, 7, 7, 0, 2, 0, 0),
            (8, 7, 7, 0, 0, 2, 0),
        ]

    def test_restart_requires_both_gate_checks_and_terminal_outcome(self):
        from promotion import Row, index

        key = (7, 7, 4, 4)
        rows = tuple(Row(*key, *row) for row in self.rows)
        self.assertEqual(index([rows], {key}), {key: rows})
        for logs in ([], [()], [rows, rows], [rows[:-1]], [rows[:4] + rows[5:]],
                     [rows[:5] + rows[6:]], [(*rows[:-1], rows[-1]._replace(cut=5))]):
            with self.subTest(logs=logs), self.assertRaises(SystemExit):
                index(logs, {key})

    def test_save_between_signal_and_restart_has_its_own_order(self):
        from promotion import Row, index

        key = (7, 7, 4, 5)
        rows = tuple(Row(*key, *row) for row in self.rows)
        saved = rows[3]._replace(event=5, state=7)
        early = (*rows[:5], saved, rows[5]._replace(state=7), rows[6]._replace(state=7, result=1))
        late = (*rows[:4], saved, rows[4]._replace(state=7), *early[-2:])
        self.assertEqual(index([early], {key}), {key: early})
        with self.assertRaises(SystemExit):
            index([late], {key})
        late = tuple(r._replace(poll=5) for r in late)
        self.assertEqual(index([late], {late[0][:4]}), {late[0][:4]: late})

    def test_controls_include_a_plausible_early_success(self):
        from promotion import Row, controls

        key = (7, 7, 4, 4)
        rows = tuple(Row(*key, *row) for row in self.rows)
        bad = list(controls({key: rows}))
        self.assertEqual(len(set(bad)), len(bad))
        self.assertNotIn(rows, bad)
        self.assertIn((*rows[:-1], rows[-1]._replace(state=7, result=1, replayed=1)), bad)
        for i, row in enumerate(rows):
            self.assertIn(rows[:i] + rows[i+1:], bad)
            for name in Row._fields[5:]:
                change = row._replace(**{name: getattr(row, name) ^ 1})
                self.assertIn((*rows[:i], change, *rows[i+1:]), bad)

    def test_repaired_first_block_rejects_a_failed_handshake(self):
        from promotion import Row, controls

        key = (7, 7, 4, 4)
        stock = tuple(Row(*key, *row) for row in self.rows)
        replay = (*stock[:-1], stock[-1]._replace(state=7, result=1, replayed=1))
        self.assertIn(stock, controls({key: replay}))
