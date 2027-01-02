"""Check schedule identity and transient block-pool observations."""

import unittest

from peer_gap import EXPORT, NATIVE, Row, controls, index
from check import changed


class PeerGapTests(unittest.TestCase):
    def setUp(self):
        self.key = (3, 1, 2)
        self.trace = (
            Row(*self.key, 1, 3, 1, 1, 3, 1, 0, 0, 2, 0, 2, 2),
            Row(*self.key, 2, 3, 1, 1, 3, 1, 3, 0, 2, 0, 2, 2),
            Row(*self.key, 3, 3, 0, 0, 1, 1, 0, 0, 2, 0, 2, 2),
            Row(*self.key, 4, 3, 0, 0, 2, 1, 0, 0, 2, 0, 2, 2),
            Row(*self.key, 1, 3, 8, 8, 3, 1, 0, 0, 2, 0, 2, 2),
            Row(*self.key, 2, 3, 8, 8, 3, 1, 3, 0, 2, 0, 2, 2),
        )

    def test_independent_schedules(self):
        self.assertEqual(NATIVE, {(h, c, r) for h in (3, 4) for c in (0, 1) for r in (1, 2)})
        self.assertLess(EXPORT, NATIVE)
        self.assertEqual({(c, r) for _, c, r in EXPORT}, {(0, 1), (0, 2), (1, 1), (1, 2)})
        for histories in ([], [()], [self.trace, self.trace], [changed(self.trace, 2, cut=0)]):
            with self.assertRaises(SystemExit):
                index(histories, {self.key})

    def test_source_body_and_progress_are_outputs(self):
        log = {self.key: self.trace}
        self.assertEqual(index([self.trace], {self.key}), log)
        bad = controls(log)
        self.assertEqual(len(bad), len(set(bad)))
        self.assertNotIn(self.trace, bad)
        for i in range(len(self.trace)):
            self.assertIn(self.trace[:i] + self.trace[i + 1:], bad)
        for i, values in [(2, dict(first=3)), (3, dict(eligible=2)), (4, dict(source=1)),
                          (5, dict(disk=3)), (5, dict(applied=3)), (5, dict(verified=3))]:
            self.assertIn(changed(self.trace, i, **values), bad)
