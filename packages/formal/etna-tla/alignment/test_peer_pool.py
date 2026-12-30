"""Check the handoff between the landing fixture and the importing pool."""

import json
import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import peer_pool as peer
import resubmit
from test_resubmit import shape


def history(key):
    prefix, route, depth = key
    held, winner = {2: (2, 1), 3: (1, 2), 4: (2, 2)}[route]
    return (peer.Row(*key, 1, 0, held, 0, 0, 1, 0, prefix, 0),
            *(peer.Row(*key, e, depth, 0, winner, 1, 1, 1, 4, mask)
              for e, mask in [(2, 0), (3, 1), (4, 3)]))


def staged(key):
    before, selected, *retries = history(key)
    fields = (selected.receipt, selected.nonce, selected.tip)
    return (peer.HeadRow(*before, 0, 0, 0, 0),
            *(peer.HeadRow(*before._replace(event=5), n, *fields) for n in range(1, key[2] + 1)),
            *(peer.HeadRow(*r, key[2], *fields) for r in [selected, *retries]))


class PeerPoolTest(unittest.TestCase):
    def test_one_execution_observation_per_block_before_selection(self):
        logs = peer.head_index(map(staged, peer.GRID))
        self.assertEqual(sum(map(len, logs.values())), 72)
        rows = logs[0, 2, 3]
        for bad in (rows[1:], rows[:2] + rows[3:], rows[:1] + rows[2:4] + rows[1:2] + rows[4:],
                    rows[:3] + rows[2:], rows[:4] + rows[5:], rows[:-1],
                    peer.changed(rows, 2, route=4), peer.changed(rows, 2, event=2)):
            with self.assertRaises(SystemExit):
                peer.head_index([bad], {(0, 2, 3)})

    def test_drop_only_the_extra_execution_rows_when_comparing_with_direct_import(self):
        direct = {key: history(key) for key in peer.GRID}
        split = {key: staged(key) for key in peer.GRID}
        peer.match_direct(direct, split)
        with self.assertRaisesRegex(SystemExit, "different schedules"):
            peer.match_direct(direct, {})
        for key, rows in split.items():
            for i in [0, -3, -2, -1]:
                with self.assertRaisesRegex(SystemExit, "direct"):
                    peer.match_direct(direct, {**split, key: peer.changed(rows, i, held=1 + rows[i].held)})

    def test_head_controls_cover_stored_receipt_and_unselected_parent(self):
        logs = peer.head_index(map(staged, peer.NATIVE), peer.NATIVE)
        bad = list(peer.head_controls(logs))
        rejected = set(bad)
        self.assertEqual(len(bad), len(rejected))
        self.assertTrue(rejected.isdisjoint(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], rejected)
                for field in peer.HeadRow._fields[4:]:
                    self.assertIn(peer.changed(rows, i, **{field: getattr(row, field) ^ 1}), rejected)
            for i, row in enumerate(rows):
                if row.event == 5:
                    early = rows[-3]._replace(event=5, blocks=row.stored, stored=row.stored)
                    self.assertIn(rows[:i] + (early,) + rows[i+1:], rejected)

    def test_two_disjoint_directions_share_six_rust_landings(self):
        grid = {(p, r, d) for p in (0, 2) for r in (2, 3, 4) for d in (1, 3)}
        self.assertEqual(peer.GRID, grid)
        self.assertFalse(peer.NATIVE & peer.DRIVEN)
        self.assertEqual(peer.NATIVE | peer.DRIVEN, grid)
        for direction in (peer.NATIVE, peer.DRIVEN):
            self.assertEqual(len(direction), 6)
            self.assertEqual({(p, 0, r) for p, r, _ in direction}, peer.CAPTURES)
        logs = peer.index(map(history, grid))
        first, *rest = logs.values()
        for bad in [[], [first, first], [first[:-1]], [first[::-1]],
                    [first[:2] + rest[0][2:]]]:
            with self.assertRaises(SystemExit):
                peer.index(bad + rest)

    def test_go_build_uses_only_the_pinned_manifest_and_replacement(self):
        identity = peer.GETH.replace("@", " ") + " h1:fixture"
        for listed, recorded, drift in [(identity, identity, False), ("", identity, False),
                                        (identity, "", False), (identity, identity, True),
                                        ("other/module v1 h1:fixture", "other/module v1 h1:fixture", False)]:
            with self.subTest(listed=listed, recorded=recorded, drift=drift), TemporaryDirectory() as tmp:
                root = Path(tmp) / "geth"

                def run(command, cwd, **kwargs):
                    if command[0] == "git":
                        self.assertEqual(command[:2], ["git", "show"])
                        return {"pin:go.mod": "fixture\n", "pin:go.sum": recorded + "\n"}[command[2]]
                    self.assertEqual(cwd, root)
                    self.assertEqual(kwargs["env"]["GOWORK"], "off")
                    self.assertEqual(kwargs["env"]["GOPROXY"], "off")
                    self.assertIn("-mod=readonly", command)
                    if command[1] == "list":
                        return listed + "\n"
                    self.assertEqual(command[:3], ["go", "test", "-c"])
                    if drift:
                        (root / "go.sum").write_text("updated\n")

                with patch.object(peer, "run", side_effect=run), patch("builtins.print"):
                    if listed == recorded == identity and not drift:
                        peer.build(root, "pin")
                    else:
                        with self.assertRaises(SystemExit):
                            peer.build(root, "pin")

    def test_capture_compares_the_whole_landing_and_workspace(self):
        client = Path("client")
        lander = (client / "crates/lander").resolve()
        model = {k: shape(k) for k in resubmit.GRID}
        captured = {k: model[k] for k in peer.CAPTURES}
        output = "\n".join([f"ETNA-WORKSPACE {lander}", *("ETNA " + json.dumps(t) for t in captured.values()),
                            "test result: ok. 1 passed; 0 failed; 0 ignored;"])
        with patch.object(peer, "tlc", return_value=model.values()), patch.object(peer, "run_case") as run:
            run.return_value = output
            self.assertEqual(peer.capture(None, client, None, {}), (captured, lander / "pool-fixtures"))
            self.assertEqual(run.call_args.args[3:], ("resubmit::capture", "ETNA_IMPORT_INPUTS"))
            run.return_value = output.replace(str(lander), "unrelated")
            with self.assertRaisesRegex(SystemExit, "workspace"):
                peer.capture(None, client, None, {})
            run.return_value = output
            key = (0, 0, 2)
            model[key] = peer.changed(model[key], 0, snapshot=1)
            with self.assertRaisesRegex(SystemExit, "disagrees"):
                peer.capture(None, client, None, {})

    def test_only_driven_inputs_reach_the_importer(self):
        source = {k: history(k) for k in peer.GRID}
        directory = Path("stage")
        inherited = {"ETNA_IMPORT_INPUTS": "[]", "ETNA_RESUBMIT_INPUTS": "[]",
                     "ETNA_POOL_FIXTURES": "unrelated"}
        for model, keys in [(None, peer.NATIVE), (source, peer.DRIVEN)]:
            direct = "\n".join("ETNA " + json.dumps(source[k]) for k in keys)
            split = "\n".join("ETNA_HEAD " + json.dumps(staged(k)) for k in keys)
            text = direct + "\n" + split
            with patch.dict(os.environ, inherited), patch.object(peer, "run", return_value=text) as run:
                logs, selected = peer.observe(directory, Path("captures"), model)
                self.assertEqual(selected, {k: staged(k) for k in keys})
                self.assertEqual(logs, {k: source[k] for k in keys})
                env = run.call_args.kwargs["env"]
                self.assertNotIn("ETNA_RESUBMIT_INPUTS", env)
                self.assertEqual(Path(env["ETNA_POOL_FIXTURES"]), Path("captures").resolve())
                if model is None:
                    self.assertNotIn("ETNA_IMPORT_INPUTS", env)
                else:
                    self.assertEqual(json.loads(env["ETNA_IMPORT_INPUTS"]), sorted(map(list, keys)))
            for bad in [text.replace("0", "false", 1), text + "\n" + text, "ETNA []", "ETNA [null]",
                        direct, split, text + "\n" + split, text + "\nETNA_HEAD [null]",
                        direct + "\n" + split.replace("0", "false", 1)]:
                with patch.object(peer, "run", return_value=bad), self.assertRaises(SystemExit):
                    peer.observe(directory, Path("captures"), model)
        with patch.object(peer, "run") as run, self.assertRaises(SystemExit):
            peer.observe(directory, Path("captures"), {})
        run.assert_not_called()

    def test_bind_pool_and_receipt_to_rust_even_at_the_same_tip(self):
        key = (2, 3, 1)
        rows = history(key)
        empty = resubmit.Row(2, 0, 3, 10, *([0] * 17))
        captures = {(2, 0, 3): (empty._replace(peer_pool=1, included=2),
                                empty._replace(event=6, receipt=2, nonce=1, paid=1, included=4))}
        peer.match_capture(captures, {key: rows})
        for i, fields in [(0, dict(held=2)), (0, dict(tip=0)), (1, dict(receipt=1)),
                          (2, dict(paid=0)), (3, dict(nonce=2)), (3, dict(tip=2))]:
            bad = list(rows)
            bad[i] = bad[i]._replace(**fields)
            with self.assertRaisesRegex(SystemExit, "capture"):
                peer.match_capture(captures, {key: bad})

    def test_controls_include_the_relay_and_both_stale_sends(self):
        logs = peer.index(map(history, peer.NATIVE), peer.NATIVE)
        bad = list(peer.controls(logs))
        rejected = set(bad)
        self.assertEqual(len(bad), len(rejected))
        self.assertTrue(rejected.isdisjoint(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], rejected)
                for field in peer.Row._fields[4:]:
                    self.assertIn(peer.changed(rows, i, **{field: getattr(row, field) ^ 1}), rejected)
            self.assertIn(peer.changed(rows, 3, rejected=1), rejected)
            self.assertIn(peer.changed(rows, 0, held=3-rows[0].held), rejected)
            self.assertIn(rows[:1] + tuple(r._replace(receipt=3-r.receipt) for r in rows[1:]), rejected)
