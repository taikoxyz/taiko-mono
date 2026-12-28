"""Check the retained-history runner without starting a network."""

from unittest import TestCase
from unittest.mock import patch

import resume_chain as runner


def histories(cases):
    for key in cases:
        root, gap, late = key
        end = root + 4
        older = end - gap
        tip = end + 2
        current = older if late else tip

        def ready(event, height, included, final, published):
            return runner.Row(*key, event, height, included, final, final, root - 1,
                              final, root, published)

        finality = runner.Row(*key, 7, 0, tip, tip, 0, 0, 0, 0, 0)
        rows = [
            ready(1, end, root, root, root),
            runner.Row(*key, 2, end, older, older, 0, 0, root, root, root),
            runner.Row(*key, 3, end, tip, older, 0, 0, root, root, root),
        ]
        if not late:
            rows.append(finality)
        rows.append(runner.Row(*key, 4, end, tip, current, 0, 0, root, root, 0))
        for h in (end + 1, end + 2):
            rows.append(runner.Row(*key, 5, h, tip, current, 0, 0, 0, 0, 0))
        if late:
            rows += [ready(6, older + 4, tip, older, 0), finality]
        rows.append(ready(8, tip + 4, tip, tip, 0))
        yield tuple(rows)


class ResumeChainTests(TestCase):
    def test_only_complete_unmixed_input_sets(self):
        traces = list(histories(runner.EXPORTED))
        self.assertEqual(set(runner.index(traces)), runner.EXPORTED)
        for bad in (traces[1:], traces + [traces[0]], [()], list(histories(runner.NATIVE)),
                    [traces[0][:-1] + traces[1][-1:], traces[1]]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                runner.index(bad)

    def test_native_runs_choose_inputs_in_rust(self):
        model = runner.index(histories(runner.EXPORTED))
        native = runner.index(histories(runner.NATIVE), native=True)
        self.assertEqual(len(model), 2)
        self.assertEqual(len(native), 4)
        self.assertLess(set(model), set(native))
        requests = []

        def network(client, executable, pins, test, variable, schedule, *, package):
            self.assertEqual((package, variable), ("bin/client", "ETNA_JOIN"))
            requests.append((test, schedule))
            if schedule is not None:
                self.assertTrue(test.endswith("::from_model"))
                return native[schedule]
            return next(native[key] for key, name in runner.NATIVE.items()
                        if test.endswith("::" + name))

        with patch.object(runner, "run_case", side_effect=network), \
                patch.object(runner, "decode", side_effect=lambda output, _: output):
            self.assertEqual(runner.observe(None, None, None, model), model)
            self.assertEqual(runner.observe(None, None, None), native)
        self.assertCountEqual([s for _, s in requests if s], list(model))
        self.assertCountEqual([name.split("::")[-1] for name, s in requests if s is None],
                              runner.NATIVE.values())

    def test_controls_distinguish_replayed_prefix_pruning_and_trust(self):
        logs = runner.index(histories(runner.NATIVE), native=True)
        bad = list(runner.controls(logs))
        self.assertEqual(len(bad), len(set(bad)))
        self.assertFalse(set(bad).intersection(logs.values()))
        for key, rows in logs.items():
            root, gap, late = key
            self.assertIn(rows[:-1], bad)
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i + 1:], bad)
                if row.event == 4:
                    self.assertIn(rows[:i] + (row._replace(published=root),) + rows[i + 1:], bad)
                if row.event == 6:
                    self.assertTrue(late)
                    self.assertIn(rows[:i] + (row._replace(matched=row.included),)
                                  + rows[i + 1:], bad)
            final = rows[-1]
            self.assertIn(rows[:-1] + (final._replace(earliest=final.floor),), bad)
            self.assertIn(rows[:-1] + (final._replace(floor=root),), bad)
            self.assertIn(tuple(row._replace(late=1 - late) for row in rows), bad)
