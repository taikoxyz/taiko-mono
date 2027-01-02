"""Check the retirement and fresh-store boundaries without Docker."""

import json
import unittest
from unittest.mock import patch

import cutover


class CutoverTest(unittest.TestCase):
    @staticmethod
    def raw(cancel, retry, cut=6, tip=11):
        rows = []

        def emit(event, generation, nonce, domain, head, comet, ready, height=0, voters=0):
            exits = (2, 1) if event == 3 else (0, 0)
            rows.append(cutover.Row(cancel, retry, event, generation, nonce, generation * cut, cut,
                                     int(not retry or event < 4), domain, head, comet,
                                     ready, ready, height, voters, *exits, 1, int(event >= 3)))

        emit(1, 0, 0, 0, tip, tip, 1)
        if cancel:
            emit(2, 0, 1, 0, tip, tip, 1)
        emit(3, 1, cancel + 1, 0, tip, 0, 0)
        if retry:
            emit(4, 1, cancel + 1, 0, tip, 0, 0)
        emit(5, 1, cancel + 1, 1, 0, 0, 0)
        emit(6, 1, cancel + 1, 1, cut, 0, 1, cut + 1)
        emit(7, 1, cancel + 1, 1, cut + 1, cut + 2, 1, cut + 1, 3)
        return tuple(rows)

    def test_cutover_requires_both_stop_paths_for_each_input(self):
        initial = {k: self.raw(*k) for k in cutover.DRIVEN}
        trapped = {k: tuple(r._replace(launcher_stop=2) if r.event == 3 else r for r in rows)
                   for k, rows in initial.items()}
        all_rows = [*initial.values(), *trapped.values()]
        paths = cutover.shutdown_paths(all_rows)
        self.assertEqual(paths, {1: initial, 2: trapped})
        for missing in all_rows:
            with self.assertRaises(SystemExit):
                cutover.shutdown_paths([rows for rows in all_rows if rows != missing])
        self.assertFalse(set(all_rows).intersection(cutover.controls(initial)))
        self.assertFalse(set(all_rows).intersection(cutover.controls(trapped)))

    def test_distance_is_checked_before_abstracting_heights(self):
        for schedule in ((0, 0), (1, 1), (0, 1), (1, 0)):
            history = self.raw(*schedule, cut=12, tip=22)
            expected = self.raw(*schedule, cut=1, tip=4)
            self.assertEqual(cutover.project(history), expected)
            for rows in (self.raw(*schedule, cut=0), self.raw(*schedule, tip=8),
                         history[1:], history[:-1], history[:-2] + history[-1:],
                         history + history[-1:], history[::-1],
                         cutover.changed(history, 1, cut=13),
                         cutover.changed(history, 0, comet=21),
                         cutover.changed(history, -2, vote=14),
                         cutover.changed(history, -1, local=14),
                         cutover.changed(history, -1, comet=13)):
                with self.assertRaises(SystemExit):
                    cutover.project(rows)

    def test_exits_publication_and_key_are_observations(self):
        raw = self.raw(1, 1)
        for altered in (cutover.changed(raw, 0, old_kept=0),
                        cutover.changed(raw, 2, old_kept=0),
                        cutover.changed(raw, 2, app_exit=0),
                        cutover.changed(raw, 2, launcher_stop=0),
                        cutover.changed(raw, 3, published=1),
                        cutover.changed(raw, 4, key=1),
                        cutover.changed(raw, 5, ready=0),
                        cutover.changed(raw, 6, voters=2)):
            self.assertNotEqual(cutover.project(altered), cutover.project(raw))

    def test_old_evidence_is_first_observed_on_exit_and_survives_replacement(self):
        rows = tuple(self.raw(*s, cut=1, tip=4) for s in ((0, 1), (1, 0)))
        controls = set(cutover.controls(cutover.index(rows, cutover.NATIVE)))
        for trace in rows:
            for i, row in enumerate(trace):
                altered = cutover.changed(trace, i, old_fatal=1 - row.old_fatal)
                self.assertIn(altered, controls)
                self.assertNotEqual(cutover.project(altered), cutover.project(trace))

    def test_all_native_rows_and_fields_are_checked(self):
        rows = tuple(self.raw(*s, cut=1, tip=4) for s in ((0, 1), (1, 0)))
        logs = cutover.index(rows, cutover.NATIVE)
        for bad in (rows[:1], rows + rows[:1], rows + (self.raw(0, 0),),
                    (rows[0][:1] + rows[1][1:], rows[1])):
            with self.assertRaises(SystemExit):
                cutover.index(bad, cutover.NATIVE)
        controls = list(cutover.controls(logs))
        self.assertEqual(len(controls), len(set(controls)))
        self.assertFalse(set(controls).intersection(rows))
        for trace in rows:
            for i, row in enumerate(trace):
                self.assertIn(trace[:i] + trace[i+1:], controls)
                for field, value in row._asdict().items():
                    wrong = 3 if field == 'launcher_stop' and value else value + 1
                    self.assertIn(cutover.changed(trace, i, **{field: wrong}), controls)

    def test_native_schedules_are_distinct_and_driven_inputs_exclude_outcomes(self):
        def output(*args, **kwargs):
            key = {"cutover::retry": (0, 1), "cutover::invalidate": (1, 0)}.get(args[3], args[5])
            return "ETNA " + json.dumps(self.raw(*key))

        model = {s: self.raw(*s, cut=1, tip=4) for s in ((0, 0), (1, 1))}
        with patch.object(cutover, "run_case", side_effect=output) as run:
            self.assertEqual(cutover.observe(None, None, {}, model), model)
            self.assertEqual(set(cutover.observe(None, None, {})), {(0, 1), (1, 0)})
            self.assertEqual([call.args[5] for call in run.call_args_list],
                             [(0, 0), (1, 1), None, None])
        with patch.object(cutover, "run_case", return_value="ETNA " + json.dumps(self.raw(1, 1))):
            with self.assertRaises(SystemExit):
                cutover.observe(None, None, {}, model)


if __name__ == "__main__":
    unittest.main()
