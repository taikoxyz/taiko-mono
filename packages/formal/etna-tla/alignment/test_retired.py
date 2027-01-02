"""Check operator absence, old-store refusal and direct installation at the current generation."""

import json
import unittest
from unittest.mock import patch

import retired
import test_cutover
from check import changed


def raw(action, early, cut=6, tip=11):
    rows = test_cutover.CutoverTest.raw(0, early, cut, tip)
    moved = rows[-4]._replace(event=11, app_exit=0, launcher_stop=0)
    refused = moved._replace(event=4, published=0)
    result = []
    for row in rows[:-3] + (moved, refused) + rows[-3:]:
        if len(result) >= len(rows) - 3:
            installed = row.event in (5, 6, 7)
            row = row._replace(generation=1 + (action == 2), nonce=1 + (action > 0),
                               domain=1 + (action == 2) if installed else 0,
                               published=0 if installed else row.published)
        result.append(retired.Row(action, *row[1:], int(row.domain > 0), int(row.domain == 1),
                                  int(row.domain == 2)))
    return tuple(result)


class RetiredTest(unittest.TestCase):
    def test_check_old_tip_and_gap_before_collapsing_heights(self):
        for action in range(3):
            for early in (0, 1):
                trace = raw(action, early, 11, 19)
                self.assertEqual(retired.project(trace), raw(action, early, 1, 4))
                for i in range(len(trace)):
                    for bad in (trace[:i] + trace[i+1:], trace[:i+1] + trace[i:],
                                changed(trace, i, cut=12), changed(trace, i, local=10),
                                changed(trace, i, vote=11), changed(trace, i, retry=1-early)):
                        with self.assertRaises(SystemExit):
                            retired.project(bad)

    def test_gap_and_old_retry_are_distinct_from_installation(self):
        trace = raw(2, 1)
        self.assertEqual([row.event for row in trace], [1, 3, 4, 11, 4, 5, 6, 7])
        for bad in (trace[:2] + trace[4:], trace[:-3] + trace[-2:],
                    trace[:3] + trace[4:5] + trace[3:4] + trace[5:],
                    changed(trace, 3, local=6), changed(trace, -1, comet=7),
                    changed(trace, -2, vote=0), raw(3, 0), ()):
            with self.assertRaises(SystemExit):
                retired.project(bad)
        self.assertEqual(raw(1, 1)[3].nonce, trace[3].nonce)
        self.assertNotEqual(raw(1, 1)[3].generation, trace[3].generation)
        for bad in (changed(trace, 3, old_kept=0), changed(trace, 3, generation=1),
                    changed(trace, 3, published=1), changed(trace, 4, old_fatal=0),
                    changed(trace, 4, home=1), changed(trace, 4, key=1),
                    changed(trace, 5, domain=1), changed(trace, 5, g1=1, g2=0),
                    changed(trace, -1, voters=2)):
            self.assertNotEqual(retired.project(bad), retired.project(trace))

    def test_only_inputs_are_driven_and_native_schedules_cover_the_other_orders(self):
        native = {"cutover::retired::unchanged": (0, 1), "cutover::retired::invalidate": (1, 0),
                  "cutover::retired::advance": (2, 1)}

        def output(*args, **kwargs):
            return "ETNA " + json.dumps(raw(*native.get(args[3], args[5])))

        model = {s: raw(*s, 1, 4) for s in [(0, 0), (1, 1), (2, 0)]}
        with patch.object(retired, "run_case", side_effect=output) as call:
            self.assertEqual(retired.observe(None, None, {}, model), model)
            logs = retired.observe(None, None, {})
            self.assertEqual(set(logs), set(native.values()))
            self.assertEqual([c.args[5] for c in call.call_args_list],
                             [(0, 0), (1, 1), (2, 0), None, None, None])
        for bad in ([logs[0, 1]], [*logs.values(), logs[2, 1]], list(model.values())):
            with self.assertRaises(SystemExit):
                retired.index(bad, retired.NATIVE)
        with patch.object(retired, "run_case", return_value="ETNA " + json.dumps(raw(1, 0))):
            with self.assertRaises(SystemExit):
                retired.observe(None, None, {}, model)

    def test_every_observation_and_field_matters(self):
        logs = {s: raw(*s, 1, 4) for s in retired.NATIVE}
        bad = list(retired.controls(logs))
        self.assertEqual(len(set(bad)), len(bad))
        self.assertFalse(set(bad).intersection(logs.values()))
        for trace in logs.values():
            for i, row in enumerate(trace):
                self.assertIn(trace[:i] + trace[i+1:], bad)
                for field, value in row._asdict().items():
                    wrong = 3 if field == 'launcher_stop' and value else value + 1
                    self.assertIn(changed(trace, i, **{field: wrong}), bad)


if __name__ == "__main__":
    unittest.main()
