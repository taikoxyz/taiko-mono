"""Check the boundary between the real header and the block-start replay."""

import os
import unittest
from unittest.mock import patch

import last_commit_bond as bond
import successor


def headers():
    # Only the terminal observation goes to the contract. The vote
    # prefixes are checked independently by SuccessorTrace.
    histories = {}
    for key in sorted(successor.INPUTS):
        power, route, delivery = key
        flag = 2 if power == 2 or delivery == 1 and route != 3 else 1
        if route == 3 and delivery == 1:
            flag = 3
        histories[key] = (successor.Row(*key, 8, 2 if route != 3 else 1, 2 if power == 2 else 1,
                                        0, flag, int(flag != 2), 3, 3, 43, 43),)
    return histories


class TestLastCommitBond(unittest.TestCase):
    def test_header_drives_every_policy_in_the_same_order(self):
        logs = headers()
        data = bond.inputs(logs)
        self.assertEqual(len(data), 10)
        self.assertEqual(data[-3:], [(3, 4, 0, 1), (3, 4, 1, 0), (3, 4, 2, 1)])
        self.assertIn((3, 3, 1, 1), data)
        self.assertEqual(data, bond.inputs(dict(reversed(list(logs.items())))))

    def test_refuse_unknown_placeholder_or_uncommitted_header(self):
        logs = headers()
        key = (3, 4, 1)
        row = logs.pop(key)[-1]
        with self.assertRaises(SystemExit):
            bond.inputs(logs)
        for fields in ({"event": 7}, {"miss": 2}, {"a_applied": 42}, {"b_applied": 42},
                       {"route": 3}, {"miss": 1}, {"miss": False}, {"embedded": 0}):
            with self.subTest(fields=fields), self.assertRaises(SystemExit):
                bond.inputs({**logs, key: (row._replace(**fields),)})

    def test_forge_takes_observed_bit_even_when_the_saved_votes_are_unchanged(self):
        logs = headers()
        expected = [(2, 2, 0, 0), (3, 2, 0, 1), (3, 2, 1, 0), (3, 2, 2, 1),
                    (3, 3, 0, 1), (3, 3, 1, 1), (3, 3, 2, 1),
                    (3, 4, 0, 1), (3, 4, 1, 0), (3, 4, 2, 1)]
        # Stop at the Forge boundary. Change the observed header while
        # keeping its schedule, local commits and process environment fixed.
        with patch.dict(os.environ, ETNA_PARENT_COMMITS="stale"), \
                patch.object(bond, "run", side_effect=InterruptedError) as launch:
            for flag, bit in ((2, 0), (1, 1)):
                key = (3, 4, 1)
                logs[key] = (logs[key][-1]._replace(embedded=flag, miss=bit),)
                expected[-2] = (*key, bit)
                with self.assertRaises(InterruptedError):
                    bond.forge(".", logs)
                payload = launch.call_args.kwargs["env"]["ETNA_PARENT_COMMITS"]
                self.assertEqual(list(map(int, payload.split(","))),
                                 [x for row in expected for x in row])
            self.assertEqual(os.environ["ETNA_PARENT_COMMITS"], "stale")

    def test_validate_individual_schedules_before_comparing(self):
        data = bond.inputs(headers())

        def fixture():
            return [tuple(bond.Row(mode, *key, h, bit if h == 43 else 0, 0, 1, 1500000000, 0,
                                   1, h, 42 if h < 128 else 128, 1500000000, 1)
                          for *key, bit in data for h in bond.HEIGHTS)
                    for mode in range(1, 5)]

        rows = fixture()
        self.assertEqual(len(bond.index(rows, data)), 40)
        for i, fields in [(0, {"power": 3}), (0, {"mode": 2}), (1, {"bit": 1}),
                          (2, {"step": 127}), (3, {"bit": 1}), (4, {"held": 2})]:
            cases = fixture()
            cases[0] = cases[0][:i] + (cases[0][i]._replace(**fields),) + cases[0][i + 1:]
            with self.subTest(fields=fields), self.assertRaises(SystemExit):
                bond.index(cases, data)
        for missing in [rows[:-1], rows + rows[-1:], [rows[0][:-1], *rows[1:]]]:
            with self.assertRaises(SystemExit):
                bond.index(missing, data)
