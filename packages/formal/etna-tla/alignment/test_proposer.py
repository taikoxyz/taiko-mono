"""The proposer comparison must consume evidence from both stores and both votes."""

import json
import runpy
import subprocess
import unittest
from unittest.mock import call, patch

from check import HERE, changed
from proposer import Row, controls, index, observe


STOCK = (
    Row(1, 1, 142, 0, 0, 0, 0, 0),
    Row(1, 2, 142, 0, 1, 0, 0, 0),
    Row(1, 3, 142, 0, 1, 1, 0, 1),
)
REPLAY = (
    Row(2, 1, 142, 1, 0, 0, 0, 0),
    Row(2, 3, 142, 1, 0, 1, 1, 0),
)


class ProposerTests(unittest.TestCase):
    def test_complete_export(self):
        self.assertEqual(index({REPLAY, STOCK}), {1: STOCK, 2: REPLAY})
        for bad in ((), (STOCK,), (REPLAY,), ((), STOCK, REPLAY), (REPLAY, STOCK, STOCK),
                    (changed(STOCK, 1, source=2), REPLAY),
                    (changed(STOCK, 0, height=141), REPLAY),
                    (STOCK[1:], REPLAY), (STOCK, REPLAY + REPLAY[-1:]),
                    (tuple(reversed(STOCK)), REPLAY)):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                index(bad)

    @patch("proposer.stock_consensus")
    def test_only_inputs_cross_the_boundary(self, stock):
        # Feed the opposite votes to the driver. They must neither select
        # nor supply the implementation observations.
        model = {2: changed(REPLAY, -1, block=0, nil=1),
                 1: changed(STOCK, -1, block=1, nil=0)}
        stock.side_effect = [{"histories": [STOCK, REPLAY]},
                             {"histories": [STOCK]}, {"histories": [REPLAY]}]
        self.assertEqual(observe("launcher"), index([STOCK, REPLAY]))
        self.assertEqual(observe("launcher", model), index([STOCK, REPLAY]))
        self.assertEqual(stock.call_args_list, [call("launcher", "--proposer-only"),
                                                call("launcher", "--proposer-only", "1"),
                                                call("launcher", "--proposer-only", "2")])

    @patch("proposer.stock_consensus")
    def test_reject_wrong_response_to_a_single_request(self, stock):
        for reply in [[], [REPLAY], [STOCK, REPLAY], [STOCK, STOCK], [changed(STOCK, 0, agrees=False)]]:
            stock.return_value = {"histories": reply}
            with self.subTest(reply=reply), self.assertRaises(SystemExit):
                observe("launcher", {1: STOCK, 2: REPLAY})

    def test_distinguish_rejection_from_a_signed_nil(self):
        altered = list(controls(index([STOCK, REPLAY])))
        self.assertEqual(len(altered), len(set(altered)))
        for rows in (STOCK, REPLAY):
            self.assertNotIn(rows, altered)
            for i in range(len(rows)):
                self.assertIn(rows[:i] + rows[i + 1:], altered)
            self.assertIn(tuple(row._replace(source=3 - row.source) for row in rows), altered)
        self.assertIn(changed(STOCK, 1, signed=1, nil=1), altered)
        self.assertIn(changed(STOCK, 2, signed=0, nil=0), altered)
        self.assertIn(changed(REPLAY, 1, block=0, nil=1), altered)


class RestoreOutputTests(unittest.TestCase):
    """Go can exit successfully even if a vote subtest never ran."""

    def setUp(self):
        runner = runpy.run_path(str(HERE.parent / "comet" / "check.py"))
        self.check = runner["check"]
        name = runner["TEST"]
        self.tests = {name}
        for height in (130, 136):
            case = f"{name}/stock_{height}"
            self.tests.update({case, f"{case}/vote_141", f"{case}/vote_142"})
        self.joined = f"{name}/stock_136/vote_142"

    def parse(self, samples, skip=None):
        events = [dict(Test=case, Action="skip" if case == skip else "pass")
                  for case in sorted(self.tests)]
        events.extend(dict(Test=case, Action="output", Output="ETNA " + json.dumps(rows))
                      for case, rows in samples)
        stdout = "\n".join(map(json.dumps, events))
        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, stdout)):
            return self.check(HERE, {}, "stock", proposer_only=True)

    def test_require_all_go_controls(self):
        sample = [(self.joined, STOCK)]
        self.assertEqual(self.parse(sample), list(map(list, STOCK)))
        for skip in sorted(self.tests):
            with self.subTest(skip=skip), self.assertRaisesRegex(SystemExit, "Missing passing tests"):
                self.parse(sample, skip=skip)

    def test_bind_to_the_correct_source_and_height(self):
        valid = (self.joined, STOCK)
        for bad in [[], [valid, valid], [(self.joined, REPLAY)],
                    [(self.joined.replace("136", "130"), STOCK)],
                    [(self.joined, changed(STOCK, 2, height=141))],
                    [(self.joined, changed(STOCK, 0, agrees=False))],
                    [(self.joined, changed(STOCK, 1, signed=2))]]:
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                self.parse(bad)
