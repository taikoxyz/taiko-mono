"""Check the disposable pruned-peer join runner without launching a network."""

from unittest import TestCase
from unittest.mock import patch

import pruned_join as join
from check import changed


def history(key):
    root, offset = key
    base = root + offset
    return (
        join.Row(*key, 1, base - 1, 1, 15, 0, 0, 0, 0, 0),
        join.Row(*key, 2, base - 1, base, 0, 1, 1, 0, 0, 0),
        join.Row(*key, 3, base - 1, base, 7, 0, 0, 0, 0, 0),
        join.Row(*key, 4, root - 2, 0, 0, 0, 0, 0, 0, root),
        *(join.Row(*key, 5, h, base, 7 if h < base else 15, 0, 0, 0, 0, 0)
          for h in range(root - 1, root + 5)),
        join.Row(*key, 6, root + 4, base, 15, 0, 0, root - 1, root, root),
    )


class PrunedJoinTests(TestCase):
    def test_inputs_exclude_observations_and_native_schedules(self):
        self.assertEqual(join.EXPORT, {(3, 1), (4, 2)})
        self.assertEqual(set(join.NATIVE), {(3, 2), (4, 1)})
        model = {key: history(key) for key in join.EXPORT}
        native = {key: history(key) for key in join.NATIVE}

        def network(client, executable, pins, test, variable, schedule, *, package):
            self.assertEqual((variable, package), ("ETNA_JOIN", "bin/client"))
            if schedule is not None:
                self.assertEqual(test, join.SUITE + "driven")
                return model[schedule]
            return next(native[k] for k, name in join.NATIVE.items() if test == join.SUITE + name)

        with patch.object(join, "run_case", side_effect=network), \
                patch.object(join, "decode", side_effect=lambda rows, _: rows):
            self.assertEqual(join.observe(None, None, None, model), model)
            self.assertEqual(join.observe(None, None, None), native)

    def test_missing_mixed_and_duplicate_cases_fail(self):
        a, b = map(history, sorted(join.EXPORT))
        for cases in ([], [a], [a, a], [a, b[1:]], [a, b[:-1] + a[-1:]]):
            with self.subTest(cases=cases), self.assertRaises(SystemExit):
                join.index(cases, join.EXPORT)

    def test_exact_peer_masks_evidence_replay_and_readiness(self):
        logs = {key: history(key) for key in join.NATIVE}
        bad = list(join.controls(logs))
        self.assertEqual(len(bad), len(set(bad)))
        self.assertFalse(set(bad).intersection(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i + 1:], bad)
                if row.mask == 7:
                    self.assertIn(changed(rows, i, mask=15), bad)
            for field in ("meta", "commit"):
                self.assertIn(changed(rows, 1, **{field: 0}), bad)
            self.assertIn(changed(rows, first=rows[-1].base), bad)
            self.assertIn(changed(rows, target=rows[-1].height), bad)
