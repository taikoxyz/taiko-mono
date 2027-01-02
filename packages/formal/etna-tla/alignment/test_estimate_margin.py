"""Keep controlled estimates separate from the default landing comparisons."""

import json
import unittest
from pathlib import Path
from unittest.mock import call, patch

import estimate_margin as margin
import overlap_trust
import same_block
from test_overlap_trust import sample as overlap
from test_same_block import sample as block


def output(*histories):
    lines = ["ETNA-WORKSPACE lander"]
    for rows in histories:
        lines.extend(["ETNA-QUOTE 21007 23632", "ETNA " + json.dumps(rows)])
    lines.append("test result: ok. 1 passed; 0 failed; 0 ignored; 2 filtered out")
    return "\n".join(lines)


class EstimateMargin(unittest.TestCase):
    def test_isolated_targets_choose_their_own_schedules(self):
        client = Path("client")
        workspace = (client / "crates/lander").resolve()
        reports = [output(block(1, 1)), output(overlap(1, 0, 2), overlap(1, 1, 2))]
        reports = [text.replace("WORKSPACE lander", f"WORKSPACE {workspace}") for text in reports]
        pins = {"image": "pinned", "worker": "native"}
        with patch.object(margin, "stage", return_value=client), \
                patch.object(margin, "images", return_value={"image": "pinned"}), \
                patch.object(margin.proof_success, "worker_bins", return_value={"worker": "native"}), \
                patch.object(same_block, "build", return_value="binary") as build, \
                patch.object(margin, "run_case", side_effect=reports * 2) as run, \
                patch.object(margin, "check") as check:
            margin.verify("jar", Path("work"), "pin", {}, False)
            build.assert_called_once_with(client, "pin")
            self.assertEqual(run.call_args_list, [
                call(client, "binary", pins, "success::overlap_trust::same_block::margin",
                     "ETNA_BLOCK_INPUTS", package="crates/lander"),
                call(client, "binary", pins, "success::overlap_trust::margin",
                     "ETNA_TRUST_INPUTS", package="crates/lander"),
            ])
            self.assertEqual([(c.args[1], set(c.args[2])) for c in check.call_args_list], [
                (same_block, {(1, 1)}), (overlap_trust, {(1, 0, 2), (1, 1, 2)})])
            with patch.object(margin, "sources", side_effect=[{}, {"script": b"changed"}]), \
                    self.assertRaisesRegex(SystemExit, "inputs changed"):
                margin.verify("jar", Path("work"), "pin", {}, False)

    def test_each_local_quote_precedes_one_matching_history(self):
        text = output(overlap(1, 0, 2), overlap(1, 1, 2))
        histories = margin.decode(text, Path("lander"), overlap_trust)
        self.assertEqual(list(histories), [(1, 0, 2), (1, 1, 2)])
        self.assertEqual(sum(map(len, histories.values())), 12)
        self.assertEqual(margin.decode(output(block(1, 1)), Path("lander"), same_block),
                         {(1, 1): block(1, 1)})
        label = "ETNA-QUOTE 21007 23632"
        for wrong in ["", label + "\n" + label, "ETNA-QUOTE 0 0", "ETNA-QUOTE 7 7",
                      "ETNA-QUOTE 21007 21007", "ETNA-QUOTE 21007 23633",
                      "ETNA-QUOTE 21007 23632 more",
                      f"ETNA-QUOTE {2**64} {2**64 + 2**61}"]:
            with self.subTest(quote=wrong), self.assertRaises(SystemExit):
                margin.decode(text.replace(label, wrong, 1), Path("lander"), overlap_trust)
        for malformed in (text + "\n" + label, text.replace(label + "\n", "", 1) + "\n" + label,
                          text.replace("WORKSPACE lander", "WORKSPACE elsewhere")):
            with self.assertRaises(SystemExit):
                margin.decode(malformed, Path("lander"), overlap_trust)

    def test_require_distinct_restart_inputs_and_a_successful_first_receipt(self):
        left, right = overlap(1, 0, 2), overlap(1, 1, 2)
        for cases in [(), (left,), (left, left), (left, right, right),
                      (left, overlap(1, 1, 2, reestimate=True)), (overlap(1, 0, 0), right)]:
            with self.subTest(cases=cases), self.assertRaises(SystemExit):
                margin.decode(output(*cases), Path("lander"), overlap_trust)
        for rows in (block(1, 2), block(2, 1), block(1, 1, True), block(1, 1)[:-1]):
            with self.assertRaises(SystemExit):
                margin.decode(output(rows), Path("lander"), same_block)

    def test_originals_and_controls_both_reach_tlc(self):
        rows = block(1, 1)
        with patch("restart.tlc", return_value={rows}) as tlc:
            margin.check("jar", same_block, {(1, 1): rows}, False)
        self.assertTrue(tlc.called)
        controls = set()
        for call in tlc.call_args_list:
            self.assertEqual(call.kwargs["module"], same_block.MODULE)
            self.assertEqual(call.kwargs["row_type"], same_block.Row)
            self.assertIn(rows, call.args[2])
            controls.update(set(call.args[2]) - {rows})
        self.assertGreater(len(controls), 100)
        for result in (set(), {rows, next(iter(controls))}):
            with patch("restart.tlc", return_value=result), self.assertRaises(SystemExit):
                margin.check("jar", same_block, {(1, 1): rows}, False)
