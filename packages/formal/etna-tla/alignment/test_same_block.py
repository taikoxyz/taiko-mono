"""Keep both first receipts in one L1 block and preserve both orders."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import same_block as block


def sample(prefix, timing, retry=False):
    """Build independent rows from the three positions of the estimate gate."""
    before = (0, 0, 0, 2, 0, 1)
    rows = []
    rival_first = int(timing > 0)
    declined = timing == 2 and prefix == 2
    quote = 1 + int(declined)

    def queued(event, local, rival, simulated, result, estimate):
        rows.append(block.Row(prefix, timing, event, local, rival,
                              0, 0, 0, 0, 0, result, *before, 0, simulated, estimate))

    queued(1, 0, 0, 0, 0, int(timing < 2))
    queued(2, 1-rival_first, rival_first, prefix if rival_first else 2, 0, int(timing < 2))
    if timing == 2:
        queued(8, 0, 1, prefix, 4 if declined else 0, quote)
    if not declined:
        queued(3, 1, 1, 1 if retry else 2, 0, quote)
    if not rival_first:
        result, other, parent = 1, 2, 0
    elif prefix == 2:
        result, other, parent = 0 if declined else 2, 1, 0
    else:
        result, other, parent = 3 if retry else 1, 1, 1
    paid = int(not declined)
    events = [(4, paid, 2 if declined else result, 1 if retry else 2, 0, 0 if retry else parent)]
    if retry:
        events.extend([(5, 1, 0, 1, 1, 0), (6, 2, 1, 2, 1, 1)])
    events.append((7, paid+int(retry), 0, 2, 2, parent))
    for event, nonce, outcome, included, finalized, link in events:
        rows.append(block.Row(prefix, timing, event, 0, 0, nonce, 1, 1+rival_first,
                              result, other, outcome, included, finalized, link,
                              finalized+2, finalized, 1, 1, included, quote))
    return tuple(rows)


def cases():
    return [sample(1, 0), sample(2, 0), sample(2, 1), sample(1, 2), sample(2, 2),
            sample(1, 1), sample(1, 1, True)]


class SameBlockTest(unittest.TestCase):
    def test_both_orders_and_both_first_receipt_outcomes(self):
        histories = cases()
        paths = block.group(histories)
        self.assertEqual(set(paths), {(p, r) for p in (1, 2) for r in (0, 1, 2)})
        self.assertEqual(block.DRIVEN, {(1, 1), (2, 0), (1, 2)})
        self.assertEqual(block.NATIVE, {(1, 0), (2, 1), (2, 2)})
        self.assertEqual([len(paths[key]) for key in sorted(paths)], [1, 2, 1, 1, 1, 1])
        for rows in histories[-2:]:
            driven = {(2, 0): histories[1], (1, 1): rows, (1, 2): histories[3]}
            self.assertEqual(block.select(paths, driven), driven)
        with self.assertRaises(SystemExit):
            block.select(paths, {(1, 1): histories[-1]})

    def test_pending_estimate_has_a_separate_observation_before_mining(self):
        prefix = sample(1, 2)
        covered = sample(2, 2)
        self.assertEqual([r.event for r in prefix], [1, 2, 8, 3, 4, 7])
        self.assertEqual([r.event for r in covered], [1, 2, 8, 4, 7])
        self.assertEqual((prefix[2].simulated, prefix[2].included, prefix[2].quote), (1, 0, 1))
        self.assertEqual((covered[2].simulated, covered[2].included, covered[2].quote), (2, 0, 2))
        self.assertEqual((prefix[4].local, prefix[4].rival, prefix[4].parent), (1, 1, 1))
        self.assertEqual((covered[2].outcome, covered[3].outcome), (4, 2))
        self.assertTrue(all((r.pending, r.nonce, r.local) == (0, 0, 0) for r in covered))
        for malformed in (prefix[:2] + prefix[3:], covered[:3] + prefix[3:4] + covered[3:],
                          sample(1, 2, True)):
            with self.assertRaises(SystemExit):
                block.schedule(malformed, block.DRIVEN | block.NATIVE)

    def test_require_each_input_outcome_and_event_exactly_once(self):
        histories = cases()
        for i, rows in enumerate(histories):
            others = histories[:i] + histories[i+1:]
            for extra in ([], [()], [rows, rows]):
                with self.assertRaises(SystemExit):
                    block.group(others + extra)
            for j, row in enumerate(rows):
                for splice in ((), (row, row), (row._replace(prefix=3-row.prefix),)):
                    with self.assertRaises(SystemExit):
                        block.group(others + [rows[:j] + splice + rows[j+1:]])
                if j:
                    with self.assertRaises(SystemExit):
                        block.group(others + [rows[:j-1] + (row, rows[j-1]) + rows[j+1:]])

    def test_fifo_requires_one_known_miner_without_existing_order(self):
        with TemporaryDirectory() as work:
            client = Path(work)
            path = client / "crates/test-harness/src/anvil.rs"
            path.parent.mkdir(parents=True)
            args = '"--slots-in-an-epoch", "1",'
            for source in ("", args + args, '"--order","fees",' + args, '"--order=fees",' + args):
                path.write_text(source)
                with self.subTest(source=source), self.assertRaises(SystemExit):
                    block.fifo(client)
                self.assertEqual(path.read_text(), source)
            path.write_text(args)
            block.fifo(client)
            self.assertEqual(' '.join(path.read_text().split()), '"--order", "fifo", ' + args)
            with self.assertRaises(SystemExit):
                block.fifo(client)

    def test_stage_separates_fifo_from_the_original_race(self):
        with TemporaryDirectory() as work, \
                patch("proof_success.stage_native") as stage, \
                patch("overlap_trust.estimate_dependencies") as deps, \
                patch("overlap_trust.build_race") as build:
            client = Path(work)
            tests = client / "crates/lander/tests"
            (tests / "formal").mkdir(parents=True)
            (tests / "formal_service.rs").write_text("mod support;\n")
            path = client / "crates/test-harness/src/anvil.rs"
            path.parent.mkdir(parents=True)
            path.write_text('"--slots-in-an-epoch", "1",')
            stage.return_value = tests
            block.build(client, "pin")
            stage.assert_called_once_with(client, "pin")
            deps.assert_called_once_with(client)
            build.assert_called_once_with(client, "formal_block")
            self.assertEqual([p.name for p in tests.glob("*.rs")], ["formal_block.rs"])
            for parent, module in (("formal_block", "join_landing"),
                                   ("formal/proof_success", "overlap_trust"),
                                   ("formal/overlap_trust", "same_block")):
                self.assertIn("mod " + module + ";", (tests / (parent + ".rs")).read_text())
                self.assertTrue((tests / "formal" / (module + ".rs")).is_file())
            self.assertIn('"fifo"', path.read_text())

    def test_estimate_checks_run_in_all_race_targets(self):
        with patch("overlap_trust.build_comet"), \
                patch("overlap_trust.build_test", return_value="binary") as build, \
                patch("overlap_trust.run") as run:
            for target in ("formal_block", "formal_trust", "formal_pending"):
                run.return_value = "1 passed"
                self.assertEqual(block.overlap_trust.build_race("client", target), "binary")
                build.assert_called_with("client", "lander", target)
                commands = [call.args[0] for call in run.call_args_list]
                for check in ("requires_matching_covered_estimate_without_submission",
                              "only_first_quote_gets_margin"):
                    name = "success::overlap_trust::estimate::" + check
                    self.assertIn(["binary", "--exact", name], commands)
                    run.side_effect = lambda cmd, cwd: "0 passed" if cmd[-1] == name else "1 passed"
                    with self.assertRaisesRegex(SystemExit, "Missing landing check"):
                        block.overlap_trust.build_race("client", target)
                run.reset_mock(side_effect=True)

    def test_only_schedule_inputs_go_to_rust(self):
        paths = block.group(cases())
        with patch("same_block.run_case", return_value="output") as run, \
                patch("same_block.parse") as parse:
            for model in (None, paths):
                keys = block.NATIVE if model is None else block.DRIVEN
                parse.return_value = [sample(*key) for key in keys]
                self.assertEqual(set(block.observe(Path("client"), "test", {}, model)), keys)
                self.assertEqual(run.call_args.args[5], None if model is None else sorted(keys))

    def test_split_block_and_wrong_order_are_independent_of_the_final_tip(self):
        logs = block.index([sample(*key) for key in block.NATIVE], block.NATIVE)
        changed = list(block.controls(logs))
        self.assertEqual(len(changed), len(set(changed)))
        self.assertTrue(set(changed).isdisjoint(logs.values()))
        covered = logs[2, 2]
        self.assertIn(tuple(r._replace(quote=1) for r in covered), changed)
        self.assertIn(tuple(r._replace(local=2, nonce=1) if r.blocks else r for r in covered), changed)
        for rows in logs.values():
            self.assertIn(tuple(r._replace(included=r.simulated) for r in rows), changed)
            for change in (dict(blocks=2), dict(first=3-rows[-1].first)):
                self.assertIn(tuple(r._replace(**change) if r.event in (4, 5, 6, 7) else r for r in rows),
                              changed)
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], changed)
                for name, value in row._asdict().items():
                    self.assertIn(rows[:i] + (row._replace(**{name: value+1}),) + rows[i+1:], changed)
