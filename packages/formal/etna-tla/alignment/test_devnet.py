"""Validate the devnet trace boundary without starting Docker."""

import fcntl
import json
import os
import signal
import sys
import time
import unittest
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import devnet


def emitted(rows):
    return f"running 1 test\nETNA {json.dumps(rows)}\n"


class DevnetTests(unittest.TestCase):
    def setUp(self):
        self.rows = [[h, h, h, *([h - 12] * 4), 12, 1, h - 13] for h in (136, 137, 137, 137, 138)]
        self.output = emitted(self.rows)
        quiet = patch("devnet.print")
        quiet.start()
        self.addCleanup(quiet.stop)

    def test_build_requires_commit_and_delivery_checks(self):
        for missing in ("takeover::commit_requires_distinct_weighted_quorum",
                        "takeover::penalty::last_commit_uses_rpc_order",
                        "takeover::delivery::requires_stable_successor_receipt"):
            with self.subTest(missing=missing), TemporaryDirectory() as directory:
                client = Path(directory)
                (client / "crates/abci/tests").mkdir(parents=True)

                def result(argv, cwd):
                    return "0 passed" if argv == ["test", "--exact", missing] else "1 passed"

                with patch.object(devnet, "build_comet"), \
                        patch.object(devnet, "build_test", return_value="test"), \
                        patch.object(devnet, "run", side_effect=result), \
                        self.assertRaisesRegex(SystemExit, missing):
                    devnet.build(client)

    def test_complete_single_history(self):
        middle = self.rows[2]
        for output in ("", self.output * 2, emitted([]), emitted(self.rows[1:]),
                       emitted(self.rows[:2] + self.rows[3:]), emitted(self.rows + [middle]),
                       emitted(self.rows[::-1]), emitted([middle[:-1], *self.rows[1:]]),
                       emitted([[True, *middle[1:]], *self.rows[1:]]),
                       emitted([[-1, *middle[1:]], *self.rows[1:]])):
            with self.subTest(output=output), self.assertRaises(SystemExit):
                devnet.observations(output)

    def test_each_measurement_has_a_distinct_control(self):
        logs = devnet.observations(self.output)
        trace = logs[devnet.CHECKPOINTS]
        bad = devnet.controls(logs)
        self.assertNotIn(trace, bad)
        self.assertEqual(len(bad), len(set(bad)))
        for i, row in enumerate(trace):
            for name, old in row._asdict().items():
                self.assertIn(devnet.changed(trace, i, **{name: old - 1}), bad)

    @patch.dict(os.environ, {"ETNA_CHECKPOINTS": "stale", "ETNA_STAKE_STEPS": "stale",
                             "ETNA_THREE_INPUTS": "stale", "ETNA_RESUBMIT_INPUTS": "stale",
                             "ETNA_LANDER_REORG_INPUTS": "stale", "ETNA_ENGINE_INPUTS": "stale",
                             "ETNA_JOINT_INPUTS": "stale"})
    def test_native_run_does_not_inherit_tlc_inputs(self):
        owners = set()
        for schedule in (devnet.CHECKPOINTS, None):
            with patch.object(devnet, "execute", return_value=self.output) as execute, \
                    patch.object(devnet, "run", return_value="") as run:
                devnet.observe(Path("."), "test", {}, schedule)
                containers, networks = run.call_args_list
                env = execute.call_args.args[2]
                self.assertNotIn("ETNA_STAKE_STEPS", env)
                self.assertNotIn("ETNA_THREE_INPUTS", env)
                self.assertNotIn("ETNA_RESUBMIT_INPUTS", env)
                self.assertNotIn("ETNA_LANDER_REORG_INPUTS", env)
                self.assertNotIn("ETNA_ENGINE_INPUTS", env)
                self.assertNotIn("ETNA_JOINT_INPUTS", set(env))
                owner = env["TAIKO_CLIENT_RS_TEST_RUN"]
                owners.add(owner)
                for call in (containers, networks):
                    self.assertEqual(call.args[0][-1], f"label=taiko-client-rs.test-run={owner}")
                if schedule is None:
                    self.assertNotIn("ETNA_CHECKPOINTS", env)
                else:
                    self.assertEqual(json.loads(env["ETNA_CHECKPOINTS"]), list(schedule))
        self.assertEqual(len(owners), 2)

    def test_stake_inputs_and_distinct_outputs(self):
        self.assertEqual(devnet.HEIGHTS, tuple(range(127, 141)))

        def rows(steps):
            return [[h, h, 8 if h >= 128 else 0, 7 if h < 137 else steps[int(h >= 138)],
                     1, 1, 1, 6 if h == 128 else 0, h - 12 if h >= 136 else 0,
                     0, 1 if h == 127 else 128]
                    for h in devnet.HEIGHTS]

        a, b = [devnet.decode(emitted(rows(order)), devnet.Stake)
                for order in [(8, 9), (9, 8)]]
        for logs in ([a], [a, a], [a, b[1:]], [a, b[::-1]], [a, b + (b[-1],)]):
            with self.subTest(logs=logs), self.assertRaises(SystemExit):
                devnet.stake_index(logs, devnet.STEPS)
        indexed = devnet.stake_index([a, b], devnet.STEPS)
        bad = devnet.stake_controls(indexed)
        self.assertEqual(len(bad), len(set(bad)))
        self.assertEqual(len(bad), 2 * (len(devnet.HEIGHTS) * len(devnet.Stake._fields) + 8))
        self.assertFalse(set(bad).intersection(indexed.values()))
        self.assertIn(devnet.changed(a, 1, updates=4), bad)
        self.assertIn(devnet.changed(b, devnet.HEIGHTS.index(139), signing=2), bad)
        self.assertIn(tuple(r for r in a if not 131 <= r.height <= 135), bad)
        self.assertIn(devnet.changed(b, 0, start=1), bad)
        self.assertIn(devnet.changed(a, 1, full=129), bad)
        self.assertIn(tuple(row._replace(start=123) for row in a), bad)
        self.assertIn(devnet.changed(b, 0, full=124), bad)

    @patch.dict(os.environ, {"ETNA_CHECKPOINTS": "stale", "ETNA_STAKE_STEPS": "stale"})
    def test_stake_replay_passes_only_the_threshold_steps(self):
        def output(steps, native=False):
            heights = (*range(127, 139), *range(127, 141)) if native else range(127, 141)
            return emitted([[h, h, 8, 7 if h < 137 else steps[int(h >= 138)], 2, 2, 2, 0, 0, 0, 128]
                            for h in heights])

        first, second = (8, 9), (9, 8)
        with patch.object(devnet, "execute", side_effect=[output(first, True), output(second, True),
                                                        output(second), output(first)]) as execute, \
                patch.object(devnet, "check_cleanup"):
            self.assertEqual(set(devnet.observe_stake(Path("."), "test", {})), devnet.STEPS)
            for call in execute.call_args_list:
                self.assertNotIn("ETNA_STAKE_STEPS", call.args[2])
                self.assertNotIn("ETNA_CHECKPOINTS", call.args[2])
            devnet.observe_stake(Path("."), "test", {}, second)
            env = execute.call_args.args[2]
            self.assertNotIn("ETNA_CHECKPOINTS", env)
            self.assertEqual(json.loads(env["ETNA_STAKE_STEPS"]), list(second))
            with self.assertRaisesRegex(SystemExit, "Unexpected committee schedules"):
                devnet.observe_stake(Path("."), "test", {}, second)

    def test_native_committee_requires_every_rebuilt_state(self):
        history = tuple(devnet.Stake(h, h, 8, 8, 2, 2, 2, 0, h - 12, 0, 128)
                        for h in range(127, 141))
        rebuilt = tuple(row._replace() for row in history[:12])
        actual = history[:12] + rebuilt + history[12:]
        projected = devnet.restored(actual)
        self.assertEqual(projected, history)
        for i, row in enumerate(rebuilt):
            self.assertIs(projected[i], row)
        for rows in [history, history[:12] + history[11:], actual[1:], actual[:-1],
                     actual[:12] + rebuilt[::-1] + actual[24:], actual + rebuilt]:
            with self.assertRaisesRegex(SystemExit, "before and after replay"):
                devnet.restored(rows)
        for i, row in enumerate(actual[:24]):
            for field, value in row._asdict().items():
                with self.subTest(i=i, field=field), self.assertRaises(SystemExit):
                    devnet.restored(devnet.changed(actual, i, **{field: value + 1}))

    @staticmethod
    def turnover(exit_at):
        after = {253: 2, 254: 0, 256: 1}[exit_at]
        updates = {256: {253: 2, 254: 6, 256: 0}, 384: {253: 0, 254: 5, 256: 2}}

        def signing(height):
            if height < 258:
                return 1
            return (after or 3) if height < 386 else 2

        def row(h):
            live = 1 if h < exit_at else int(h >= exit_at + 2) * 2
            stored = 1 if h < 256 else (after if h < 384 else 2)
            return devnet.Turnover(
                h, exit_at if h >= exit_at else 0, live, 8 if live else 6,
                h, h // 128 * 128, stored, 8 if stored else 6,
                signing(h), signing(h + 1), signing(h + 2),
                updates.get(h, {}).get(exit_at, 0), h - 12,
            )
        return tuple(map(row, (*range(252, 261), *range(380, 389))))

    def test_turnover_requires_persistent_exit_and_all_heights(self):
        a, b, c = map(self.turnover, (253, 254, 256))
        self.assertEqual(devnet.turnover_index([b, c, a], devnet.EXITS), {253: a, 254: b, 256: c})
        for wrong in [a[1:], a[:-1], a[::-1], a[:4] + a[3:], b, a[:9] + b[9:],
                      devnet.changed(a, 9, signing=1), devnet.changed(a, 8, full=128),
                      devnet.changed(a, 0, exit_height=253), devnet.changed(a, 1, exit_height=0),
                      devnet.changed(a, 3, exit_height=254), devnet.changed(a, -1, exit_height=0)]:
            with self.subTest(wrong=wrong), self.assertRaises(SystemExit):
                devnet.turnover_index([wrong, b, c], devnet.EXITS)
        with self.assertRaises(SystemExit):
            devnet.turnover_index([a, c], devnet.EXITS)

    def test_turnover_controls_include_equal_stake_and_timing(self):
        logs = {h: self.turnover(h) for h in (253, 254, 256)}
        for start in (0, 9):
            window = {key: rows[start:start + 9] for key, rows in logs.items()}
            bad = devnet.turnover_controls(window)
            self.assertEqual(len(bad), len(set(bad)))
            self.assertFalse(set(window.values()).intersection(bad))
            self.assertIn(devnet.changed(window[253], 4, stored=1), bad)
            self.assertIn(devnet.changed(window[256], 6, live=1), bad)
            if start == 0:
                self.assertIn(devnet.changed(window[253], 5, signing=2), bad)
                self.assertIn(devnet.changed(window[254], 4, updates=4), bad)
            else:
                self.assertIn(devnet.changed(window[254], 4, updates=2), bad)
                self.assertIn(devnet.changed(window[256], 6, signing=1), bad)

    def test_turnover_pairs_windows_by_exit_and_checks_both_directions(self):
        logs = {h: self.turnover(h) for h in (253, 254, 256)}
        first = {h: rows[:9] for h, rows in logs.items()}
        second = {h: rows[9:] for h, rows in logs.items()}
        windows = [list(first.values()), list(reversed(second.values()))]
        with patch.object(devnet, "tlc", side_effect=windows):
            model = devnet.turnover_model(None, "TakeoverTrace")
        self.assertEqual(model, logs)
        # Alter different columns in each direction. Passing model rows
        # twice would otherwise hide a routing error.
        def alter(group, **fields):
            return {h: tuple(row._replace(**fields) for row in rows) for h, rows in group.items()}

        driven, native = alter(logs, updates=42), alter(logs, checkpoint=42)
        with patch.object(devnet, "compare") as compare:
            devnet.compare_turnover(None, "TakeoverTrace", model, driven, native, False)
        self.assertEqual(compare.call_count, 2)
        for call, name, rows in zip(compare.call_args_list, ("SeatTurnover", "SeatRefresh"),
                                    (first, second)):
            self.assertEqual(call.args[1:4], (name, "TakeoverTrace", devnet.Turnover))
            self.assertEqual(call.args[4:7], (rows, alter(rows, updates=42),
                                              alter(rows, checkpoint=42)))

    @staticmethod
    def repeated(rows):
        # Keep distinct objects so we can tell which copy TLC receives.
        return (rows[:9] + tuple(row._replace() for row in rows[:9]) +
                rows[9:14] + tuple(row._replace() for row in rows[9:]))

    def test_turnover_replay_checks_both_cuts_and_projects_the_rebuilt_rows(self):
        for exit_at in (253, 254, 256):
            rows = self.turnover(exit_at)
            actual = self.repeated(rows)
            projected = devnet.restored_turnover(actual)
            self.assertEqual(projected, rows)
            for row, copy in zip(projected, actual[9:18] + actual[23:]):
                self.assertIs(row, copy)
            for bad in [rows, actual[9:], actual[:18] + actual[23:], actual[:-1],
                        actual[:9] + actual[9:18][::-1] + actual[18:], actual + rows[-1:]]:
                with self.assertRaisesRegex(SystemExit, "before and after replay"):
                    devnet.restored_turnover(bad)
            # Every field of both copies matters, including H384's queued set.
            for i, row in enumerate(actual[:28]):
                for field, value in row._asdict().items():
                    bad = devnet.changed(actual, i, **{field: value ^ 1})
                    with self.subTest(exit=exit_at, index=i, field=field), \
                            self.assertRaises(SystemExit):
                        devnet.restored_turnover(bad)

    @patch.dict(os.environ, {"ETNA_CHECKPOINTS": "stale", "ETNA_STAKE_STEPS": "stale",
                             "ETNA_EXIT_HEIGHT": "stale"})
    def test_turnover_native_and_driven_inputs(self):
        outputs = [emitted(self.repeated(self.turnover(h))) for h in (253, 254, 256)]
        outputs.extend(emitted(self.turnover(h)) for h in (254, 253))
        with patch.object(devnet, "execute", side_effect=outputs) as execute, \
                patch.object(devnet, "check_cleanup"):
            self.assertEqual(set(devnet.observe_turnover(Path("."), "test", {})), devnet.EXITS)
            for call in execute.call_args_list:
                for key in ("ETNA_CHECKPOINTS", "ETNA_STAKE_STEPS", "ETNA_EXIT_HEIGHT"):
                    self.assertNotIn(key, call.args[2])
            devnet.observe_turnover(Path("."), "test", {}, 254)
            env = execute.call_args.args[2]
            self.assertEqual(env["ETNA_EXIT_HEIGHT"], "254")
            self.assertNotIn("ETNA_STAKE_STEPS", env)
            self.assertNotIn("ETNA_CHECKPOINTS", env)
            with self.assertRaises(SystemExit):
                devnet.observe_turnover(Path("."), "test", {}, 254)

    def test_turnover_replay_is_required_only_for_native_runs(self):
        plain = [emitted(self.turnover(h)) for h in (253, 254, 256)]
        with patch.object(devnet, "run_case", side_effect=plain), \
                self.assertRaisesRegex(SystemExit, "before and after replay"):
            devnet.observe_turnover(Path("."), "test", {})
        replay = emitted(self.repeated(self.turnover(254)))
        with patch.object(devnet, "run_case", return_value=replay), \
                self.assertRaisesRegex(SystemExit, "unordered turnover"):
            devnet.observe_turnover(Path("."), "test", {}, 254)

    @staticmethod
    def penalty(stop):
        def group(h):
            if h < 258:
                return 2000
            return (0 if stop == 225 else 1620) if h < 386 else 1500

        def row(h):
            n = max(h - stop - 1, 0)
            eff = (2000, 1800, 1620, 1458)[min(n // 10, 3)] if h < 270 else 1500
            return devnet.Penalty(
                h, int(n > 0 and group(h - 1) > 0 and h <= 261), int(1 <= n <= 30),
                n if n < 30 else 0, eff, int(n < 30 or h >= 270), h, h // 128 * 128,
                6000 + group(h + 2), group(h), group(h + 1), group(h + 2),
                (6 if stop == 225 else 1) if h in (256, 384) else 0,
            )

        return tuple(map(row, (*range(225, 261), 269, 270, *range(380, 387))))

    def test_penalty_requires_both_outages_and_consistent_prefixes(self):
        a, b = map(self.penalty, (225, 226))
        first = [a[:36], b[:36]]
        with patch.object(devnet, "tlc", side_effect=[first, [b, a]]):
            self.assertEqual(devnet.penalty_model(None, "PenaltyTrace"), {225: a, 226: b})
        with patch.object(devnet, "tlc", side_effect=[first, [devnet.changed(a, 31, held=1), b]]), \
                self.assertRaisesRegex(SystemExit, "release window"):
            devnet.penalty_model(None, "PenaltyTrace")
        for wrong in [a[1:], a[:-1], a[::-1], a[:36] + a[37:], b,
                      devnet.changed(a, 2, missed=0), tuple(r._replace(missed=0) for r in a)]:
            with self.subTest(wrong=wrong), self.assertRaises(SystemExit):
                devnet.penalty_index([wrong, b], devnet.STOPS)
        with self.assertRaises(SystemExit):
            devnet.penalty_index([a], devnet.STOPS)

    def test_penalty_controls_cover_release_and_return(self):
        logs = {stop: self.penalty(stop) for stop in devnet.STOPS}
        for group, at in ((devnet.release_prefix(logs), 31), (logs, 42)):
            bad = devnet.penalty_controls(group)
            self.assertEqual(len(bad), len(set(bad)))
            self.assertFalse(set(bad).intersection(group.values()))
            for rows in group.values():
                for field, value in rows[at]._asdict().items():
                    self.assertIn(devnet.changed(rows, at, **{field: value ^ 1}), bad)
                self.assertIn(devnet.changed(rows, at + 2, signing=rows[at].signing), bad)
        bad = devnet.penalty_controls(devnet.release_prefix(logs))
        self.assertIn(devnet.changed(logs[225][:36], 32, bit=1), bad)
        self.assertIn(devnet.changed(logs[226][:36], 32, eff=1620), bad)
        bad = devnet.penalty_controls(logs)
        self.assertIn(devnet.changed(logs[225], 37, total=7500), bad)

    @patch.dict(os.environ, {"ETNA_MISS_STOP": "stale", "ETNA_EXIT_HEIGHT": "stale"})
    def test_penalty_native_cases_bind_the_correct_stop(self):
        a, b = (emitted(self.penalty(stop)) for stop in (225, 226))
        with patch.object(devnet, "execute", side_effect=[a, b, a, b, b]) as execute, \
                patch.object(devnet, "check_cleanup"):
            self.assertEqual(set(devnet.observe_penalty(Path("."), "test", {})), {225, 226})
            for call in execute.call_args_list:
                self.assertNotIn("ETNA_MISS_STOP", call.args[2])
                self.assertNotIn("ETNA_EXIT_HEIGHT", call.args[2])
            devnet.observe_penalty(Path("."), "test", {}, 225)
            self.assertEqual(execute.call_args.args[2]["ETNA_MISS_STOP"], "225")
            with self.assertRaises(SystemExit):
                devnet.observe_penalty(Path("."), "test", {}, 225)
            with self.assertRaises(SystemExit):
                devnet.observe_penalty(Path("."), "test", {})

    @staticmethod
    def eligibility(node):
        first = 119 if node == 3 else 131
        weight = 1800 if node == 3 else 2000

        def row(h):
            count = h - first + 1 if first <= h <= 133 else 0
            bit = int(count > 0)
            return devnet.Eligibility(
                node, h, bit, bit, count, weight if h >= 128 else 2000, 1, h,
                128 if h >= 128 else 1, 6000 + weight if h >= 128 else 0,
                weight if h >= 130 else 0, weight if h >= 129 else 0,
                weight if h >= 128 else 0, 6 if h == 128 else 0)

        return tuple(map(row, range(117, 141)))

    def test_eligibility_offline_key_and_contiguous_heights(self):
        a, b = map(self.eligibility, (3, 5))
        logs = devnet.eligibility_index([b, a], devnet.OFFLINE)
        self.assertEqual(logs, {3: a, 5: b})
        for cases in ([a], [a, a], [b, a[1:]], [a[::-1], b], [b, a[:-1]],
                      [a[:8] + a[7:], b], [a[:12] + b[12:], b]):
            with self.subTest(cases=cases), self.assertRaises(SystemExit):
                devnet.eligibility_index(cases, devnet.OFFLINE)
        bad = devnet.eligibility_controls(logs)
        self.assertEqual((len(bad), len(set(bad))), (52, 52))
        self.assertFalse(set(logs.values()).intersection(bad))
        self.assertIn(devnet.changed(a, 2, missed=0, bit=0, count=0), bad)
        self.assertIn(devnet.changed(b, 13, missed=1, bit=1, count=1), bad)
        self.assertIn(devnet.changed(a, 14, count=1), bad)
        self.assertIn(devnet.changed(b, 17, count=3), bad)

    def test_return_uses_only_commit_flags_to_select_a_prediction(self):
        a, b = map(self.eligibility, (3, 5))
        # A recovered node voted nil at 133 and for the block at 134.
        # H134 counts miss 16. Only the next block resets the count.
        late = devnet.changed(a, 17, missed=1, bit=1, count=16)
        groups = {3: {(1, 0, 0, 0, 0, 0, 0): late, (0,) * 7: a}, 5: {(0,) * 7: b}}
        for rows in (late, devnet.changed(late, 17, count=0), devnet.changed(late, 18, bit=1),
                     devnet.changed(late, 16, missed=0), devnet.changed(late, 20, signing=2000)):
            selected = devnet.select_eligibility(groups, {3: rows, 5: b})
            self.assertEqual(selected, {3: late, 5: b})
        with self.assertRaises(SystemExit):
            devnet.select_eligibility(groups, {3: a})
        with self.assertRaises(SystemExit):
            devnet.select_eligibility(groups, {3: devnet.changed(a, 21, missed=2), 5: b})
        absent = a[:17] + tuple(row._replace(missed=1) for row in a[17:])
        groups[3][(1,) * 7] = absent
        with self.assertRaises(SystemExit):
            devnet.select_eligibility(groups, {3: absent, 5: b})

    def test_return_requires_every_schedule_once_per_key(self):
        traces = []
        for node in (3, 5):
            rows = self.eligibility(node)
            for flags in product((0, 1), repeat=7):
                traces.append(rows[:17] + tuple(
                    row._replace(missed=flag) for row, flag in zip(rows[17:], flags)))
        groups = devnet.eligibility_model(reversed(traces))
        self.assertEqual({node: len(group) for node, group in groups.items()}, {3: 128, 5: 128})
        for bad in (traces[1:], traces[:-1] + [traces[0]],
                    traces + [devnet.changed(traces[0], 17, count=16)],
                    traces[:-1] + [devnet.changed(traces[-1], 18, missed=2)]):
            with self.assertRaises(SystemExit):
                devnet.eligibility_model(bad)

    @patch.dict(os.environ, {"ETNA_OFFLINE_NODE": "stale", "ETNA_MISS_STOP": "stale"})
    def test_native_eligibility_does_not_reuse_driven_input(self):
        a, b = (emitted(self.eligibility(node)) for node in (3, 5))
        with patch.object(devnet, "execute", side_effect=[a, b, b, a]) as execute, \
                patch.object(devnet, "check_cleanup"):
            self.assertEqual(set(devnet.observe_eligibility(Path("."), "test", {})), {3, 5})
            for call in execute.call_args_list:
                self.assertNotIn("ETNA_OFFLINE_NODE", call.args[2])
                self.assertNotIn("ETNA_MISS_STOP", call.args[2])
            devnet.observe_eligibility(Path("."), "test", {}, 5)
            self.assertEqual(execute.call_args.args[2]["ETNA_OFFLINE_NODE"], "5")
            with self.assertRaises(SystemExit):
                devnet.observe_eligibility(Path("."), "test", {}, 5)

    def test_native_runs_discard_inherited_schedules_but_keep_binary_pins(self):
        schedules = {"ETNA_RETIRED", "ETNA_CUTOVER", "ETNA_INTERRUPTED", "ETNA_DELIVERY",
                     "ETNA_SERVICE_INPUTS", "ETNA_NATIVE_INPUTS", "ETNA_HOST_INPUTS", "ETNA_TRUST_INPUTS",
                     "ETNA_BLOCK_INPUTS", "ETNA_PENDING_INPUTS", "ETNA_CHARGE_INPUTS",
                     "ETNA_REFERENCE_INPUTS", "ETNA_SWITCH_INPUTS", "ETNA_NEW_CASE"}
        with patch.dict(os.environ, dict.fromkeys(schedules, "stale")), \
                patch.object(devnet, "execute", return_value="ok") as execute, \
                patch.object(devnet, "check_cleanup"):
            for data in (None, [0, 1]):
                pins = {"ETNA_NATIVE_BIN": "native-worker"}
                devnet.run_case(Path("."), "test", pins, "sample", "ETNA_NEW_CASE", data)
                env = execute.call_args.args[2]
                self.assertEqual(env["ETNA_NATIVE_BIN"], "native-worker")
                self.assertEqual(env.get("ETNA_NEW_CASE"), None if data is None else json.dumps(data))
                self.assertFalse((schedules - {"ETNA_NEW_CASE"}).intersection(env))

    def test_failed_run_checks_cleanup(self):
        with patch.object(devnet, "execute", side_effect=SystemExit("test failed")), \
                patch.object(devnet, "run", return_value="") as run:
            with self.assertRaisesRegex(SystemExit, "test failed"):
                devnet.observe(Path("."), "test", {})
            self.assertEqual(run.call_count, 2)
        with patch.object(devnet, "execute", return_value=self.output), \
                patch.object(devnet, "run", side_effect=["", "leftover"]):
            with self.assertRaisesRegex(SystemExit, "resources remain"):
                devnet.observe(Path("."), "test", {})

    @patch.dict(os.environ, {"ETNA_REJOIN": "stale", "ETNA_JOIN": "stale"})
    def test_governance_run_uses_the_client_and_only_its_own_input(self):
        with patch.object(devnet, "execute", return_value="output") as execute, \
                patch.object(devnet, "check_cleanup"):
            for mode in (None, 2):
                devnet.run_case(Path("client"), "test", {}, "native", "ETNA_REJOIN", mode,
                                package="bin/client")
                _, cwd, env, _ = execute.call_args.args
                self.assertEqual(cwd, Path("client/bin/client"))
                self.assertEqual(env.get("ETNA_REJOIN"), None if mode is None else "2")
                self.assertNotIn("ETNA_JOIN", env)

    @patch.dict(os.environ, {"DOCKER_HOST": "unix://fixture", "DOCKER_CONTEXT": ""})
    def test_governance_pins_the_actual_contract_anvil(self):
        with TemporaryDirectory() as temp:
            client = Path(temp)
            (client / "tests").mkdir()
            rev = "a" * 40
            (client / "Cargo.toml").write_text('alethia-reth-node = { rev = "' + rev + '" }')
            (client / "tests/entrypoint.sh").write_text(
                "export ANVIL_IMAGE=${ANVIL_IMAGE:-unused}\n"
                "export LANDER_ANVIL_IMAGE=${LANDER_ANVIL_IMAGE:-contracts}\n"
                "export ALETHIA_RETH_IMAGE=${ALETHIA_RETH_IMAGE:-el@sha256:abcd}\n")
            def inspect(cmd, cwd):
                name = cmd[-1]
                self.assertIn(name, ("contracts", "el@sha256:abcd"))
                return json.dumps([{"Id": name + "-id", "Config": {
                    "Labels": {"org.opencontainers.image.revision": rev}}}])
            with patch.object(devnet, "run", inspect):
                self.assertEqual(devnet.images(client, anvil="LANDER_ANVIL_IMAGE"),
                                 {"LANDER_ANVIL_IMAGE": "contracts-id",
                                  "ALETHIA_RETH_IMAGE": "el@sha256:abcd-id"})

    def test_interrupt_reaches_owned_client_processes(self):
        # Recovery starts external ABCI and consensus commands below the Rust binary.
        script = """
import os, signal, sys
from pathlib import Path
def wait_for_child(*_):
    os.wait()
    sys.exit(0)
signal.signal(signal.SIGTERM, wait_for_child)
signal.signal(signal.SIGUSR1, lambda *_: os.kill(os.getppid(), signal.SIGTERM))
if os.fork() == 0:
    def stop(*_):
        Path("client-stopped").touch()
        sys.exit(0)
    signal.signal(signal.SIGTERM, stop)
    signal.alarm(4)
    os.kill(os.getppid(), signal.SIGUSR1)
    signal.pause()
else:
    while True:
        signal.pause()
"""
        interrupts = []
        previous = signal.signal(signal.SIGTERM, lambda sig, _: interrupts.append(sig))
        try:
            with TemporaryDirectory() as temp:
                with self.assertRaises(SystemExit):
                    devnet.execute([sys.executable, "-c", script], temp, os.environ,
                                   interrupts, timeout=5)
                self.assertTrue(Path(temp, "client-stopped").exists())
        finally:
            signal.signal(signal.SIGTERM, previous)

    def test_exiting_leader_cannot_leave_an_owned_client(self):
        # The Rust signal hook can exit without waiting for its external clients.
        # A lock distinguishes a surviving client from an unreaped zombie.
        script = """
import fcntl, os, signal, sys, time
from pathlib import Path
if os.fork() == 0:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    signal.alarm(5)
    with open("client", "w") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        Path("held").touch()
        signal.pause()
while not Path("held").exists():
    time.sleep(0.01)
if sys.argv[1] == "interrupt":
    os.kill(os.getppid(), signal.SIGTERM)
    signal.pause()
sys.exit(7)
"""
        for outcome in ("interrupt", "failure"):
            with self.subTest(outcome=outcome), TemporaryDirectory() as temp:
                interrupts = []
                previous = signal.signal(signal.SIGTERM, lambda sig, _: interrupts.append(sig))
                try:
                    with self.assertRaises(SystemExit) as stopped:
                        devnet.execute([sys.executable, "-c", script, outcome], temp, os.environ,
                                       interrupts, timeout=5)
                finally:
                    signal.signal(signal.SIGTERM, previous)
                if outcome == "interrupt":
                    self.assertEqual(stopped.exception.code, 128 + signal.SIGTERM)
                else:
                    self.assertIn("failed (7)", str(stopped.exception))
                with Path(temp, "client").open() as stream:
                    deadline = time.monotonic() + 1
                    while True:
                        try:
                            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
                            break
                        except BlockingIOError:
                            if time.monotonic() >= deadline:
                                self.fail("external client survived its test process")
                            time.sleep(0.01)

    def test_interrupt_reaps_child_before_cleanup(self):
        # An isolated child acknowledges the forwarded signal on disk.
        probe = """
import os, signal, sys
from pathlib import Path
def stopped(sig, frame):
    Path("stopped").write_text(str(sig))
    sys.exit(0)
sig = int(sys.argv[1])
signal.signal(sig, stopped)
os.kill(os.getppid(), sig)
signal.pause()
"""
        execute = devnet.execute
        for sig in (signal.SIGINT, signal.SIGTERM):
            old = signal.getsignal(sig)
            with self.subTest(signal=sig), TemporaryDirectory() as temp:
                def start(command, cwd, env, interrupts):
                    self.assertIsNot(signal.getsignal(sig), old)
                    return execute([sys.executable, "-c", probe, str(int(sig))],
                                   temp, env, interrupts, timeout=5)

                def cleanup(client, owner):
                    self.assertEqual(Path(temp, "stopped").read_text(), str(int(sig)))

                with patch.object(devnet, "execute", start), \
                        patch.object(devnet, "check_cleanup", cleanup):
                    with self.assertRaises(SystemExit) as error:
                        devnet.observe(Path(temp), "test", {})
                self.assertEqual(error.exception.code, 128 + sig)
                self.assertIs(signal.getsignal(sig), old)


if __name__ == "__main__":
    unittest.main()
