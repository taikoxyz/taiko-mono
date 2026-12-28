"""The L1 schedules contain replies only. Observations must come from the app."""

import unittest

from anchor_rpc import DRIVEN, NATIVE, Row, actions, controls, histories, observe
from unittest.mock import patch


def fixture():
    # One proposal miss, then one successful read above the requested height.
    return tuple(Row(1, i, *data) for i, data in enumerate((
        (1, 0, 65, 2, 65, 0, 0),
        (4, 0, 0, 2, 65, 0, 0),
        (1, 4, 67, 2, 65, 0, 0),
        (2, 4, 66, 2, 65, 0, 0),
        (5, 0, 0, 2, 65, 1, 0),
        (6, 0, 0, 3, 66, 1, 0),
        (8, 0, 0, 3, 66, 1, 0),
    ), 1))


class AnchorRpcTest(unittest.TestCase):
    def test_real_header_fallback_must_sustain_a_timestamp_conflict(self):
        self.assertIn((9,) * 7, DRIVEN.values())
        self.assertIn((8,) * 7, NATIVE.values())
        self.assertIn((8, 8, 8, 8, 9, 8, 8), NATIVE.values())

    def test_only_finality_replies_drive_the_application(self):
        run = fixture()
        self.assertEqual(actions(histories([run], {1: (4,)})), {(1, 4)})
        self.assertEqual(actions({1: run[:-1] + (run[-1]._replace(payload=10),)}), {(1, 4)})

    def test_dropped_duplicate_and_relabelled_records_are_not_coverage(self):
        run = fixture()
        for traces in ([], [()], [run, run], [run[:1] + run[2:]],
                       [run[:2] + (run[2]._replace(sample=3),) + run[3:]],
                       [run[:-1] + (run[-1]._replace(mode=2),)]):
            with self.subTest(traces=traces), self.assertRaises(SystemExit):
                histories(traces, {1: (4,)})

    def test_control_set_includes_the_point_where_the_store_changes(self):
        run = fixture()
        changes = list(controls({1: run}))
        self.assertEqual(len(changes), len(set(changes)))
        self.assertNotIn(run, changes)
        self.assertIn(run[:-1], changes)
        self.assertIn(run[:4] + (run[4]._replace(disk=3),) + run[5:], changes)
        self.assertIn(run[:3] + (run[3]._replace(number=67),) + run[4:], changes)

    def test_observations_use_integer_fields(self):
        run = fixture()
        with patch("anchor_rpc.replay", return_value=[(run[0]._replace(fatal=False), *run[1:])]):
            with self.assertRaisesRegex(SystemExit, "Invalid observation"):
                observe(None, {1: run})
