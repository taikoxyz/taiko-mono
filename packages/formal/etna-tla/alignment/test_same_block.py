"""Keep both first receipts in one L1 block and preserve both orders."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import same_block as block


def sample(prefix, rival_first, retry=False):
    before = (0, 0, 0, 2, 0, 1)
    rows = []
    simulated = (0, prefix if rival_first else 2, 1 if retry else 2)
    for event, local, rival in [(1, 0, 0), (2, 1-rival_first, rival_first), (3, 1, 1)]:
        rows.append(block.Row(prefix, rival_first, event, local, rival,
                              0, 0, 0, 0, 0, 0, *before, 0, simulated[event-1]))
    if not rival_first:
        result, other, parent = 1, 2, 0
    elif prefix == 2:
        result, other, parent = 2, 1, 0
    else:
        result, other, parent = 3 if retry else 1, 1, 1
    events = [(4, 1, result, 1 if retry else 2, 0, 0 if retry else parent)]
    if retry:
        events.extend([(5, 1, 0, 1, 1, 0), (6, 2, 1, 2, 1, 1)])
    events.append((7, 1+int(retry), 0, 2, 2, parent))
    for event, nonce, outcome, included, finalized, link in events:
        rows.append(block.Row(prefix, rival_first, event, 0, 0, nonce, 1, 1+rival_first,
                              result, other, outcome, included, finalized, link,
                              finalized+2, finalized, 1, 1, included))
    return tuple(rows)


def cases():
    return [sample(1, 0), sample(2, 0), sample(2, 1), sample(1, 1), sample(1, 1, True)]


class SameBlockTest(unittest.TestCase):
    def test_both_orders_and_both_first_receipt_outcomes(self):
        histories = cases()
        paths = block.group(histories)
        self.assertEqual(set(paths), {(p, r) for p in (1, 2) for r in (0, 1)})
        self.assertEqual(block.DRIVEN, {(1, 1), (2, 0)})
        self.assertEqual(block.NATIVE, {(1, 0), (2, 1)})
        self.assertEqual([len(paths[key]) for key in sorted(paths)], [1, 2, 1, 1])
        for rows in histories[-2:]:
            driven = {(2, 0): histories[1], (1, 1): rows}
            self.assertEqual(block.select(paths, driven), driven)
        with self.assertRaises(SystemExit):
            block.select(paths, {(1, 1): histories[-1]})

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
                patch("same_block.build_comet"), patch("same_block.build_test") as build:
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
            build.assert_called_once_with(client, "lander", "formal_block")
            self.assertEqual([p.name for p in tests.glob("*.rs")], ["formal_block.rs"])
            for parent, module in (("formal_block", "join_landing"),
                                   ("formal/proof_success", "overlap_trust"),
                                   ("formal/overlap_trust", "same_block")):
                self.assertIn("mod " + module + ";", (tests / (parent + ".rs")).read_text())
                self.assertTrue((tests / "formal" / (module + ".rs")).is_file())
            self.assertIn('"fifo"', path.read_text())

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
        for rows in logs.values():
            self.assertIn(tuple(r._replace(included=r.simulated) for r in rows), changed)
            for change in (dict(blocks=2), dict(first=3-rows[-1].first)):
                self.assertIn(tuple(r._replace(**change) if r.event >= 4 else r for r in rows),
                              changed)
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], changed)
                for name, value in row._asdict().items():
                    self.assertIn(rows[:i] + (row._replace(**{name: value+1}),) + rows[i+1:], changed)
