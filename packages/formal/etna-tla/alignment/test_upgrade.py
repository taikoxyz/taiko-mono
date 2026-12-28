"""Check the two observation boundaries in the upgrade comparison."""

import unittest

import upgrade


class UpgradeTests(unittest.TestCase):
    @staticmethod
    def calls():
        first = upgrade.Call(2, 1, 0, 1, 1, 7224, 1, 0, 1, 7224, 0,
                             (1 << 48) | ((upgrade.NOW + 7224) << 96))
        last = first._replace(step=2, now=12, time=10000, rules_time=10000,
                              raw=(1 << 48) | (((1 << 48) - 1) << 96))
        return first, last

    def test_forward_pass_supplies_calls_only(self):
        rows = tuple(upgrade.call_row(2, call) for call in self.calls())
        reopened = tuple(row._replace(mode=12) for row in rows)
        expected = "2,1,0,1,1,7224,2,2,12,1,1,10000"
        for sample in (rows, tuple(r._replace(status=0, following=9, stop=99) for r in rows)):
            self.assertEqual(upgrade.actions({(2,): sample, (12,): reopened}), expected)
        with self.assertRaises(SystemExit):
            upgrade.actions({(2,): rows, (12,): (reopened[0], reopened[1]._replace(time=0))})

    def test_only_the_final_slot_is_handed_to_the_app(self):
        first, last = self.calls()
        self.assertEqual(upgrade.schedules({(2, 1, 2): (first, last)}),
                         [(2, f"0x{last.raw:064x}")])
        for call in (first, last):
            for field in ("active", "following", "rules_time", "stop", "raw"):
                bad = call._replace(**{field: getattr(call, field) ^ 1})
                with self.subTest(step=call.step, field=field), self.assertRaises(SystemExit):
                    upgrade.schedules({(2, 1, 2): tuple(bad if c == call else c
                                                        for c in (first, last))})
        with self.assertRaises(SystemExit):
            upgrade.schedules({(2, 1, 2): (first, last._replace(raw=last.raw | (1 << 192)))})

    def test_missing_commit_or_reopen_is_detected(self):
        self.assertEqual(upgrade.steps(1), (1, 2, 3, 4, 5, 6, 7, 8, 9))
        self.assertEqual(upgrade.steps(13), (1, 2, 3, 4, 5, 6, 7, 8, 90, 9, 10))
        case = 13
        rows = tuple(upgrade.Block(case, step, *([0] * 10)) for step in upgrade.steps(case)[2:])
        self.assertEqual(len(upgrade.join(case, self.calls_for(case), rows)), 11)
        for bad in (rows[:6] + rows[7:], rows[:-1], rows[::-1],
                    rows[:-1] + (rows[-1]._replace(mode=3),)):
            with self.assertRaises(SystemExit):
                upgrade.join(case, self.calls_for(case), bad)

    def calls_for(self, case):
        return tuple(call._replace(mode=case - 10) for call in self.calls())
