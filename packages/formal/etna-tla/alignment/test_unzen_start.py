import unittest

from check import changed
from unzen_start import DRIVEN, NATIVE, Row, controls, index


def samples(lag, advance):
    return tuple(Row(lag, advance, event, *([0] * (len(Row._fields) - 3)))
                 for event in range(2 - lag, 11))


class UnzenStartTest(unittest.TestCase):
    def test_grid(self):
        self.assertEqual(DRIVEN | NATIVE, {(0, 0), (1, 0), (0, 1), (1, 1)})
        self.assertFalse(DRIVEN & NATIVE)
        for keys in (DRIVEN, NATIVE):
            logs = [samples(*key) for key in keys]
            self.assertEqual(index(logs, keys).keys(), keys)
            for incomplete in (logs[1:], logs + logs[:1], logs + [()], [logs[0][1:]] + logs[1:]):
                with self.assertRaises(SystemExit):
                    index(incomplete, keys)

    def test_rejects_mixed_input_and_missing_or_reordered_events(self):
        trace = samples(1, 0)
        for broken in (changed(trace, 5, advance=1), trace[:2] + trace[3:],
                       trace[:4] + trace[3:], trace[1::-1] + trace[2:]):
            with self.assertRaises(SystemExit):
                index([broken], {(1, 0)})

    def test_start_observations(self):
        early, direct = samples(1, 0), samples(0, 1)
        bad = list(controls(index([early, direct], NATIVE)))
        self.assertEqual(len(bad), len(set(bad)))
        self.assertNotIn(early, bad)
        self.assertNotIn(direct, bad)
        for field in Row._fields[2:]:
            self.assertIn(changed(early, 4, **{field: getattr(early[4], field) ^ 1}), bad)
        self.assertIn(early[:2] + early[3:], bad)
        self.assertIn(changed(early, 2, gate=2), bad)
        self.assertIn(changed(direct, 5, confirmed=121), bad)
        self.assertIn(changed(direct, 7, ready=1), bad)
        self.assertIn(tuple(row._replace(lag=0) for row in early), bad)
        self.assertIn(tuple(row._replace(advance=0) for row in direct), bad)
