"""Check the full-node join trace driver without a running client."""

import unittest
from unittest.mock import patch

import join


class JoinTests(unittest.TestCase):
    @staticmethod
    def halted():
        paths = {}
        for imported, parent, tip, root, wait in (
                (1, 0, 1, 0, False), (2, 0, 2, 0, False), (3, 0, 3, 3, False),
                (10, 9, 10, 10, False), (0, 0, 10, 10, True), (2, 2, 10, 10, True),
                (8, 7, 10, 10, True), (8, 8, 10, 8, False)):
            key = imported, parent, tip
            rows = []
            if wait:
                rows.append(join.Row(*key, 1, 0, 0, 0, 0, 0))
            floor = root - 2 if root else 0
            commits = [(3, h) for h in range(floor + 1, tip + 1)]
            for event, height in ((2, floor), *commits, (4, tip), (5, 0), (7, 0)):
                earliest = floor + 1 if event in (4, 7) else 0
                rows.append(join.Row(*key, event, floor, root, height, earliest,
                                     root if event < 5 else 0))
            paths[key] = tuple(rows)
        return paths

    def test_halted_tip_must_reauthenticate_without_a_new_block(self):
        logs = self.halted()
        self.assertEqual(join.index(logs.values(), halted=True), logs)
        with self.assertRaises(SystemExit):
            join.index(logs.values())
        with self.assertRaises(SystemExit):
            join.index(self.traces().values(), halted=True)
        bad = join.controls(logs)
        self.assertEqual(len(bad), len(set(bad)))
        self.assertFalse(set(logs.values()).intersection(bad))
        for rows in logs.values():
            ready, restart, again = rows[-3:]
            self.assertEqual((ready.height, restart.height, again.height), (ready.target, 0, 0))
            self.assertIn(rows[:-2], bad)
            if ready.root:
                self.assertIn((*rows[:-2], restart._replace(published=ready.root), again), bad)
            self.assertIn((*rows[:-1], restart._replace(event=6, height=1), again), bad)
            self.assertIn((*rows[:-1], again._replace(earliest=again.earliest + 1)), bad)

    def test_same_el_and_tip_do_not_identify_the_bootstrap_root(self):
        logs = self.halted()
        bad = join.controls(logs)
        skipped, linked = logs[8, 7, 10], logs[8, 8, 10]
        self.assertIn(tuple(row._replace(parent=8) for row in skipped), bad)
        self.assertIn(tuple(row._replace(parent=7) for row in linked), bad)
        self.assertIn((*linked[:-3], linked[-3]._replace(height=8), *linked[-2:]), bad)
        for trace, first, root, earliest in ((skipped, 1, 10, 9), (linked, 2, 8, 7)):
            self.assertEqual(trace[0].event, first)
            self.assertEqual((trace[-1].root, trace[-1].earliest), (root, earliest))
            self.assertEqual([r.height for r in trace if r.event == 3], list(range(earliest, 11)))

    def test_halted_and_moving_peers_have_distinct_drivers(self):
        requests = []
        logs = self.halted()

        def simulate(client, executable, pins, test, variable, schedule, *, package):
            self.assertEqual((variable, package), ("ETNA_JOIN", "bin/client"))
            requests.append((test, schedule))
            if schedule is not None:
                self.assertEqual(test, "held_from_model")
                return logs[tuple(schedule)]
            return next(rows for key, rows in logs.items() if join.HELD[key] == test)

        with patch.object(join, "run_case", side_effect=simulate), \
                patch.object(join, "decode", side_effect=lambda output, _: output):
            self.assertEqual(join.observe(None, None, None, logs, halted=True), logs)
            self.assertEqual(join.observe(None, None, None, halted=True), logs)
        self.assertCountEqual([s for _, s in requests if s is not None], logs.keys())
        native = [t for t, s in requests if s is None]
        self.assertCountEqual(native, ["held_one", "held_two", "held_three", "held_tip",
                                       "held_empty", "held_shallow", "held_between", "held_linked"])

    @staticmethod
    def traces():
        paths = {}
        for imported, parent, target in (
                (0, 0, 0), (1, 0, 1), (2, 0, 2), (3, 0, 3),
                (2, 2, 10), (8, 7, 10), (10, 9, 10), (10, 11, 12), (10, 0, 9)):
            key = imported, parent, target
            rows = []

            def emit(event, floor=0, root=0, height=0, earliest=0, published=None):
                rows.append(join.Row(*key, event, floor, root, height, earliest,
                                     root if published is None else published))

            if imported in (2, 8) and target == 10:
                emit(1)
            if (imported, parent, target) == (10, 0, 9):
                emit(8)
                emit(9)
                target = 10
            root = 10 if target in (10, 12) else 3 if target == 3 else 0
            floor = max(0, root - 2)
            emit(2, floor, root, floor)
            for h in range(floor + 1, target + 1):
                emit(3, floor, root, h)
            emit(4, floor, root, target, floor + 1)
            emit(5, floor, root, published=0)
            for step in (1, 2):
                emit(6, floor, root, step, published=0)
            emit(7, floor, root, 2, floor + 1, published=0)
            paths[key] = tuple(rows)
        return paths

    def test_older_import_preserves_the_first_root(self):
        trace = self.traces()[(10, 11, 12)]
        self.assertEqual([r.event for r in trace], [2, 3, 3, 3, 3, 4, 5, 6, 6, 7])
        self.assertEqual([r.height for r in trace[1:5]], [9, 10, 11, 12])
        self.assertEqual((trace[5].height, trace[5].root, trace[5].floor), (12, 10, 8))
        self.assertIn((10, 11, 12), join.CASES)

    def test_l1_wait_is_distinct_from_el_backfill(self):
        paths = self.traces()
        ahead = paths[10, 0, 9]
        self.assertIn((10, 0, 9), join.CASES)
        self.assertEqual([r.event for r in ahead], [8, 9, 2, 3, 3, 4, 5, 6, 6, 7])
        self.assertTrue(all(r.target == 9 for r in ahead))
        self.assertEqual((ahead[2].root, ahead[5].height), (10, 10))
        bad = join.controls(paths)
        self.assertIn((ahead[0]._replace(event=1), *ahead[1:]), bad)
        self.assertIn((ahead[0]._replace(published=10), *ahead[1:]), bad)
        self.assertIn((ahead[0], ahead[1]._replace(event=2, floor=8, root=10, height=8,
                                                    published=10), *ahead[2:]), bad)
        self.assertIn((*ahead[:5], ahead[5]._replace(height=9), *ahead[6:]), bad)

    def test_reopen_retains_the_base_and_withdraws_publication(self):
        for rows in self.traces().values():
            before, start, first, second, ready = rows[-5:]
            self.assertEqual([r.event for r in rows[-5:]], [4, 5, 6, 6, 7])
            self.assertEqual([r.height for r in rows[-4:]], [0, 1, 2, 2])
            self.assertEqual(before.published, before.root)
            self.assertEqual(before.earliest, ready.earliest)
            self.assertTrue(all((r.root, r.floor, r.published) == (before.root, before.floor, 0)
                                for r in (start, first, second, ready)))

    def test_unique_complete_input_matrix(self):
        paths = self.traces()
        self.assertEqual(join.index(paths.values()), paths)
        traces = list(paths.values())
        for bad in ([], traces[1:], traces + [traces[0]], traces + [()],
                    traces[:-1] + [(traces[-1][0], *traces[-2][1:])]):
            with self.assertRaises(SystemExit):
                join.index(bad)

    def test_controls_are_distinct_and_exercise_each_route(self):
        paths = self.traces()
        bad = join.controls(paths)
        self.assertEqual(len(bad), len(set(bad)))
        self.assertFalse(set(bad).intersection(paths.values()))
        for key, trace in paths.items():
            self.assertIn(trace[:-1], bad)
            if trace[0].event == 1:
                self.assertIn(trace[1:], bad)
            if trace[-1].root:
                wrong = trace[-4]._replace(published=trace[-1].root)
                self.assertIn((*trace[:-4], wrong, *trace[-3:]), bad)
                self.assertIn(tuple(r if r.event < 5 else r._replace(root=0) for r in trace), bad)
            self.assertIn((*trace[:-1], trace[-1]._replace(earliest=trace[-1].earliest + 1)), bad)

    def test_only_exogenous_inputs_cross_into_the_client(self):
        requests = []
        paths = self.traces()

        def simulate(client, executable, pins, test, variable, schedule, *, package):
            self.assertEqual((test, variable, package), ("from_model", "ETNA_JOIN", "bin/client"))
            requests.append(schedule)
            return paths[tuple(schedule)]

        with patch.object(join, "run_case", side_effect=simulate), \
                patch.object(join, "decode", side_effect=lambda output, _: output):
            self.assertEqual(join.observe(None, None, None, paths), paths)
        self.assertCountEqual(requests, paths.keys())

    def test_native_cases_do_not_receive_model_inputs(self):
        paths = self.traces()
        requests = []

        def simulate(client, executable, pins, test, variable, schedule, *, package):
            self.assertIsNone(schedule)
            self.assertNotEqual(test, "from_model")
            requests.append(test)
            return next(trace for key, trace in paths.items() if join.CASES[key] == test)

        with patch.object(join, "run_case", side_effect=simulate), \
                patch.object(join, "decode", side_effect=lambda output, _: output):
            self.assertEqual(join.observe(None, None, None), paths)
        self.assertEqual(len(set(requests)), len(paths))

    def test_mislabeled_native_case_is_rejected(self):
        with patch.object(join, "run_case", return_value=""), \
                patch.object(join, "decode", return_value=self.traces()[(2, 0, 2)]):
            with self.assertRaises(SystemExit):
                join.observe(None, None, None)
