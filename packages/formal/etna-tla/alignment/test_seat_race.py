"""Check which parent and which actions cross the staking replay boundary."""

import json
import os
import unittest
from pathlib import Path
from unittest.mock import patch

import seat_race as race


def cases():
    # The rows around the release are literal. The client must use the
    # word on the preceding row even when two new owners take seats.
    rows = [
        (2, 126, 1, 0, 8, 0, 769, 0, 0, 2, 2000, 0, 4, 0, 15, 126, 123, 8000, 769, 0),
        (2, 127, 1, 2, 8, 2, 0, 769, 0, 0, 1800, 3000, 5, 200, 15, 127, 123, 8000, 769, 0),
        (2, 128, 1, 3, 0, 1, 257, 769, 0, 0, 2000, 3000, 5, 200, 11, 128, 128, 9000, 0, 769),
        (2, 129, 1, 0, 2, 0, 257, 769, 1, 0, 2000, 3000, 5, 200, 11, 129, 128, 9000, 0, 769),
    ]
    return tuple(race.Row(*row) for row in rows)


class SeatRaceTests(unittest.TestCase):
    def test_parent_words_and_client_results_follow_the_same_trace(self):
        rows = cases()
        self.assertEqual(race.parent_inputs(rows), [
            (2, 126, 1, 769), (2, 127, 1, 769), (2, 128, 1, 0), (2, 129, 1, 257)])
        masks = [[2, 126, 8], [2, 127, 8], [2, 128, 0], [2, 129, 2]]
        self.assertEqual(race.steps(rows, masks), [
            (2, 126, 1, 0, 8), (2, 127, 1, 2, 8), (2, 128, 1, 3, 0), (2, 129, 1, 0, 2)])
        for bad in (masks[1:], masks + masks[-1:], masks[::-1], masks[:2] + masks[1:3],
                    [*masks[:2], [2, 128, 8], masks[3]], [*masks[:2], [2, 128, False], masks[3]],
                    [*masks[:-1], [2, 129, 8]], [*masks[:-1], [1, 129, 2]]):
            with self.subTest(masks=bad), self.assertRaises(SystemExit):
                race.steps(rows, bad)

    def test_no_cross_schedule_parent(self):
        rows = cases()
        first = rows[0]._replace(mode=3, step=124, missing=0)
        self.assertEqual(race.parent_inputs((*rows, first))[4], (3, 124, 0, 769))

    def test_exact_modes_and_heights(self):
        base = cases()[0]
        logs = [tuple(base._replace(mode=m, step=h) for h in range(124, 133)) for m in range(1, 5)]
        self.assertEqual(len(race.histories(logs)), 4)
        for bad in (logs[1:], [*logs, logs[0]], [*logs[1:], logs[0][::-1]],
                    [*logs[1:], logs[0][1:]], [*logs[1:], race.changed(logs[0], 3, missing=2)],
                    [*logs[1:], race.changed(logs[0], 3, action=4)]):
            with self.assertRaises(SystemExit):
                race.histories(bad)

    def test_controls_include_the_height_and_every_other_release_field(self):
        first, release, retry, remapped = cases()
        before = (first._replace(step=124, snapshot=124, missing=0, bitmap=0, count3=0),
                  first._replace(step=125, snapshot=125, count3=1))
        after = tuple(remapped._replace(step=h, snapshot=h, missing=0, bitmap=0, count1=0)
                      for h in range(130, 133))
        rows = (*before, first, release, retry, remapped, *after)
        bad = race.controls({(2, *race.HEIGHTS): rows})
        self.assertEqual((len(bad), len(set(bad))), (28, 28))
        self.assertNotIn(rows, bad)
        for field, value in release._asdict().items():
            candidate = rows[:3] + (release._replace(**{field: value ^ 1}),) + rows[4:]
            self.assertIn(candidate, bad)

    @patch.dict(os.environ, {"ETNA_RACE_STEPS": "stale"})
    def test_native_forge_never_uses_driven_actions(self):
        base = cases()[0]
        results = {}
        for mode in range(1, 5):
            logs = ["RACE 0x" + "".join(f"{x:064x}" for x in base._replace(mode=mode, step=h))
                    for h in range(124, 133)]
            results[f"test_race{mode}()"] = {"status": "Success", "decoded_logs": logs}
        out = json.dumps({"alignment/SeatRaceTrace.t.sol:SeatRaceTraceTest": {"test_results": results}})
        with patch.object(race, "run", return_value=out) as run:
            self.assertEqual(len(race.forge(Path("."), [(2, 127, 1, 2, 8)])), 4)
            self.assertEqual(run.call_args.kwargs["env"]["ETNA_RACE_STEPS"], "2,127,1,2,8")
            self.assertEqual(len(race.forge(Path("."))), 4)
            self.assertNotIn("ETNA_RACE_STEPS", run.call_args.kwargs["env"])
