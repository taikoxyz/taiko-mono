"""Check coverage and rejection of transient block-sync divergences."""

import unittest

from pruned_peer import INPUTS, Row, controls, index


class PrunedPeerTests(unittest.TestCase):
    def setUp(self):
        self.key = (3, 2)
        # The prefix arrives out of order. Block 2 needs the overlap at 3.
        self.trace = (
            Row(3, 2, 4, 2, 1, 3, 0, 0, 1, 1, 2, 2, 1, 0, 2, 0, 0),
            Row(3, 2, 4, 1, 1, 3, 0, 0, 1, 1, 2, 2, 1, 1, 2, 0, 0),
            Row(3, 2, 5, 1, 0, 3, 0, 0, 1, 1, 2, 2, 1, 2, 0, 1, 1),
            Row(3, 2, 3, 0, 0, 3, 0, 0, 1, 1, 3, 3, 1, 2, 0, 1, 1),
        )

    def test_inputs(self):
        self.assertEqual(INPUTS, {(3, 2), (3, 3), (4, 3), (4, 4)})
        reply = self.trace[0]._replace(height=3)
        trace = (*self.trace, reply, reply._replace(source=2))
        self.assertEqual(index([trace], {self.key}), {self.key: trace})
        for cases in ([], [()], [trace, trace], [trace[:1] + (trace[1]._replace(offer=3),)]):
            with self.subTest(cases=cases), self.assertRaises(SystemExit):
                index(cases, {self.key})

    def test_native_overlap_must_use_the_other_order(self):
        reply = self.trace[0]._replace(height=3)
        native = reply._replace(source=2), reply
        self.assertEqual(index([native], {self.key}, order=(2, 1))[self.key], native)
        for log in (native[:1], native[::-1], (reply, reply)):
            with self.subTest(log=log), self.assertRaises(SystemExit):
                index([log], {self.key}, order=(2, 1))

    def test_shortest_and_longest_missing_prefix(self):
        from pruned_peer import NATIVE
        self.assertEqual(NATIVE, {(k, offer) for k in range(2, 7) for offer in (k - 1, k)})
        self.assertLess(INPUTS, NATIVE)

    def test_either_source_can_supply_the_overlap_first(self):
        first = self.trace[0]._replace(height=3, source=2, second=0)
        second = first._replace(source=1)
        log = first, second
        bad = controls({self.key: log})
        self.assertNotIn((second, first), bad)
        self.assertIn((first, first), bad)
        self.assertIn((second, second), bad)

    def test_exact_intermediates(self):
        trace = self.trace
        bad = controls({self.key: trace})
        self.assertNotIn(trace, bad)
        self.assertEqual(len(set(bad)), len(bad))
        self.assertIn((trace[1], trace[0], *trace[2:]), bad)
        self.assertIn((trace[0]._replace(source=2), *trace[1:]), bad)
        for i, row in enumerate(trace):
            self.assertIn(trace[:i] + trace[i + 1:], bad)
            for field in ("body", "seen", "header", "commit", "limit", "caught", "first",
                          "second", "disk", "applied"):
                wrong = row._replace(**{field: getattr(row, field) ^ 1})
                self.assertIn((*trace[:i], wrong, *trace[i + 1:]), bad)
