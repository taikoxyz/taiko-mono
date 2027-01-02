"""Check the operator interruption boundaries without a live devnet."""

import json
import unittest
from unittest.mock import patch

import cutover
import interrupted as runner
import test_cutover
from check import changed


def history(cancel, retry, cut=6, tip=11):
    rows = test_cutover.CutoverTest.raw(cancel, retry, cut, tip)
    pending = rows[-2]
    stopped_app = pending._replace(event=8, vote=0, ready=0, key=0)
    stopped_pair = pending._replace(event=9, ready=0, key=0)
    replay = pending._replace(event=10)
    before = () if cancel else (stopped_app,)
    after = (stopped_pair, replay) if cancel or retry else ()
    return rows[:-2] + before + (pending,) + after + rows[-1:]


class InterruptedTest(unittest.TestCase):
    def test_interruption_is_distinct_from_uninterrupted_cutover(self):
        for key in ((0, 0), (1, 1), (0, 1), (1, 0)):
            trace = history(*key, cut=12, tip=21)
            self.assertEqual(runner.project(trace), history(*key, cut=1, tip=4))
            with self.assertRaises(SystemExit):
                cutover.project(trace)
            with self.assertRaises(SystemExit):
                runner.project(test_cutover.CutoverTest.raw(*key))
            for i, row in enumerate(trace):
                for bad in (trace[:i] + trace[i+1:], trace[:i+1] + trace[i:],
                            changed(trace, i, cut=13), changed(trace, i, vote=row.vote + 1)):
                    with self.assertRaises(SystemExit):
                        runner.project(bad)

    def test_no_early_signature_no_lost_vote_and_no_tip_confirmation(self):
        rows = history(0, 1)
        for bad in (changed(rows, -5, vote=7), changed(rows, -3, vote=0),
                    changed(rows, -2, vote=0), changed(rows, -1, comet=7),
                    rows[:-3] + rows[-2:-1] + rows[-3:-2] + rows[-1:],
                    rows[:1] + rows, history(0, 1, tip=8)):
            with self.assertRaises(SystemExit):
                runner.project(bad)
        for bad in (changed(rows, -5, ready=1), changed(rows, -3, key=1),
                    changed(rows, -3, old_kept=0), changed(rows, -2, old_fatal=0),
                    changed(rows, -2, key=0), changed(rows, -1, voters=2)):
            self.assertNotEqual(runner.project(bad), runner.project(rows))

    def test_native_cases_are_fresh_and_controls_cover_each_field(self):
        native = {"cutover::interrupted::both": (0, 1),
                  "cutover::interrupted::pending": (1, 0)}

        def output(*args, **kwargs):
            key = native.get(args[3], args[5][:2] if args[5] else ())
            return "ETNA " + json.dumps(history(*key))

        model = {s: history(*s, cut=1, tip=4) for s in ((0, 0), (1, 1))}
        with patch.object(runner, "run_case", side_effect=output) as run:
            self.assertEqual(runner.observe(None, None, {}, model), model)
            logs = runner.observe(None, None, {})
            self.assertEqual(set(logs), {(0, 1), (1, 0)})
            self.assertEqual([call.args[5] for call in run.call_args_list],
                             [(0, 0, 1, 0), (1, 1, 0, 1), None, None])
        for bad in ([logs[0, 1]], [*logs.values(), logs[0, 1]], list(model.values())):
            with self.assertRaises(SystemExit):
                runner.index(bad, runner.NATIVE)
        controls = list(runner.controls(logs))
        self.assertEqual(len(set(controls)), len(controls))
        self.assertFalse(set(controls).intersection(logs.values()))
        for trace in logs.values():
            for i, row in enumerate(trace):
                self.assertIn(trace[:i] + trace[i+1:], controls)
                for field, value in row._asdict().items():
                    wrong = 3 if field == 'launcher_stop' and value else value + 1
                    self.assertIn(changed(trace, i, **{field: wrong}), controls)


if __name__ == "__main__":
    unittest.main()
