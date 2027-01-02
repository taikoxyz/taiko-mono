"""Recovery and peer rejoin trace checks without Docker."""

import json
import unittest
from pathlib import Path
from unittest.mock import patch

import rejoin


class RejoinTests(unittest.TestCase):
    @staticmethod
    def raw(mode, cut=6, extra=0):
        later = mode in (2, 4, 6, 8)
        repeat = mode in (5, 6, 7, 8)
        cancel = mode in (7, 8)
        retained = mode not in (3, 4)
        tip = cut + 4 + extra if later else cut
        comet = tip if later else 0
        decided = tip + (2 if retained else 1)
        stopped = decided + 2 + extra
        gap = stopped + 2
        returned = gap + 3 + extra
        target = tip if mode == 4 or repeat else cut
        rows = []
        generation, nonce, start = 1, 1, cut

        def emit(event, local, marker, keyed, vote, checkpoint):
            floor = tip - 2 if mode == 4 and event >= 3 else 0
            ready = int(event in (1, 3, 4, 6, 7, 8, 9))
            client = generation - int(event == 10)
            app, launcher = (2, 1) if event == 10 else (0, 0)
            rows.append(rejoin.Row(mode, event, client, local, marker, int(keyed), int(vote),
                                   checkpoint, floor, ready, generation, nonce, start, app, launcher))

        emit(1, tip, comet, True, 1, cut)
        if repeat:
            emit(8, tip, comet, True, 0, tip)
            if cancel:
                nonce += 1
                emit(9, tip, comet, True, 0, tip)
            generation, nonce, start, comet = 2, nonce + 1, tip, 0
            emit(10, tip, 0, False, 0, tip)
            emit(1, tip, comet, True, 1, tip)
        if mode == 4:
            emit(2, 0, 0, False, 0, cut)
        emit(3, tip, comet, retained, retained, target)
        emit(4, decided, decided, True, 2 if retained else 0, target)
        emit(5, stopped, gap, False, 0, target)
        emit(6, returned, returned, True, 2, target)
        emit(7, returned + extra, returned + 2 * extra, True, 2, returned + extra)
        return tuple(rows)

    @classmethod
    def trace(cls, mode):
        return cls.raw(mode, cut=1)

    def test_compare_real_heights_before_projection(self):
        for mode in range(1, 9):
            rows = self.raw(mode, cut=13, extra=5)
            self.assertEqual(rejoin.project(rows), self.trace(mode))
            saved, opened, decision, away, back, landed = rows[0], *rows[-5:]
            for changed in (
                rejoin.changed(rows, 0, settled=0),
                rejoin.changed(rows, 0, local=saved.local + 1),
                rejoin.changed(rows, -5, local=opened.local + 1),
                rejoin.changed(rows, -4, local=decision.local + 1),
                rejoin.changed(rows, -3, local=decision.local + 1),
                rejoin.changed(rows, -3, comet=away.local + 1),
                rejoin.changed(rows, -2, local=away.comet + 2),
                rejoin.changed(rows, -2, comet=back.local + 1),
                rejoin.changed(rows, -1, local=landed.settled - 1),
                rejoin.changed(rows, -1, comet=landed.settled - 1),
                rejoin.changed(rows, -1, settled=back.local - 1),
                rows[:1], rows[1:], rows + rows[-1:],
            ):
                with self.assertRaises(SystemExit):
                    rejoin.project(changed)
            for i, row in enumerate(rows):
                for field in ("generation", "key", "vote", "ready", "nonce", "l1_generation",
                              "app_exit", "launcher_stop"):
                    raw = rejoin.changed(rows, i, **{field: getattr(row, field) + 1})
                    self.assertNotEqual(rejoin.project(raw), self.trace(mode))

    def test_landing_during_start_is_an_observation(self):
        raw = self.raw(4, extra=2)
        with self.assertRaises(SystemExit):
            rejoin.project(raw[:1] + raw[2:])
        delayed = rejoin.changed(raw, 2, settled=raw[0].settled)
        self.assertNotEqual(rejoin.project(delayed), self.trace(4))

    def test_floor_is_exact_and_survives_the_second_restart(self):
        rows = self.raw(4, cut=9, extra=8)
        for i in range(2, len(rows)):
            with self.assertRaises(SystemExit):
                rejoin.project(rejoin.changed(rows, i, floor=rows[0].local - 1))
            empty = rejoin.changed(rows, i, floor=0)
            self.assertNotEqual(rejoin.project(empty), self.trace(4))
        # The floor remains exact when the last checkpoint advances further.
        with self.assertRaises(SystemExit):
            rejoin.project(rejoin.changed(rows, -1, floor=rows[-1].settled))

    def test_finalized_generation_halts_the_peer_before_opening_a_new_home(self):
        for mode in (5, 6, 7, 8):
            raw = self.raw(mode, extra=3)
            live, stopped, second = raw[-8:-5]
            self.assertEqual((live.key, live.ready, live.generation, live.l1_generation),
                             (1, 1, 1, 1))
            self.assertEqual((stopped.event, stopped.generation, stopped.l1_generation,
                              stopped.key, stopped.ready, stopped.app_exit, stopped.launcher_stop),
                             (10, 1, 2, 0, 0, 2, 1))
            self.assertEqual(second.generation, stopped.l1_generation)
            for bad in (raw[:-7] + raw[-6:], raw[:-7] + (second, stopped) + raw[-5:]):
                with self.assertRaises(SystemExit):
                    rejoin.project(bad)
            for field in ("app_exit", "launcher_stop"):
                changed = rejoin.changed(raw, -7, **{field: 0})
                self.assertNotEqual(rejoin.project(changed), self.trace(mode))
            if mode in (7, 8):
                self.assertEqual(raw[1]._replace(event=9, nonce=2), raw[2])

    def test_exit_order_may_change_only_the_observed_stop(self):
        primary = {m: self.trace(m) for m in rejoin.MODES}
        other = {m: rejoin.changed(rows, -7, launcher_stop=2)
                 for m, rows in primary.items() if m >= 5}
        inputs = [*primary.values(), *other.values()]
        paths = rejoin.shutdown_paths(inputs)
        self.assertEqual(paths[1], primary)
        for i in range(len(inputs)):
            with self.assertRaises(SystemExit):
                rejoin.shutdown_paths(inputs[:i] + inputs[i+1:])
        for bad in (other[8], rejoin.changed(other[8], -7, launcher_stop=3),
                    rejoin.changed(other[8], -7, app_exit=0)):
            with self.assertRaises(SystemExit):
                rejoin.shutdown_paths(inputs + [bad] if bad == other[8] else inputs[:-1] + [bad])
        observed = {**primary, 5: other[5], 7: other[7]}
        self.assertEqual(rejoin.select_shutdown(paths, observed), observed)
        altered = {**observed, 5: rejoin.changed(other[5], -7, ready=1)}
        self.assertEqual(rejoin.select_shutdown(paths, altered), observed)
        for bad in (0, 3):
            modified = {**observed, 5: rejoin.changed(other[5], -7, launcher_stop=bad)}
            with self.assertRaises(SystemExit):
                rejoin.select_shutdown(paths, modified)
        self.assertFalse(set(inputs).intersection(rejoin.controls(observed)))

    def test_second_recovery_resets_only_the_new_comet_store(self):
        for mode in (5, 6, 7, 8):
            rows = self.raw(mode, cut=7, extra=9)
            first, peer, second = rows[0], rows[1], rows[-6]
            self.assertEqual((second.local, second.comet), (first.local, 0))
            self.assertEqual((peer.start, second.start), (first.settled, first.local))
            self.assertEqual((second.generation, second.nonce), (2, 2 + int(mode > 6)))
            for changed in (rows[:1] + rows[2:], rows[:1] + rows[-5:],
                            rows[:-6] + rows[-5:], rows[:-6] + rows[-5:-4] + rows[-5:]):
                with self.assertRaises(SystemExit):
                    rejoin.project(changed)
            with self.assertRaises(SystemExit):
                rejoin.project(rejoin.changed(rows, -1, start=rows[-1].settled))
            bad = rejoin.changed(rows, -6, start=0)
            self.assertNotEqual(rejoin.project(bad), self.trace(mode))
            if first.local != first.settled:
                stale = rejoin.changed(rows, -6, start=first.settled)
                old_wal = rejoin.changed(rows, -6, comet=first.comet)
                for bad in (stale, old_wal):
                    self.assertNotEqual(rejoin.project(bad), self.trace(mode))
            if mode > 6:
                with self.assertRaises(SystemExit):
                    rejoin.project(rows[:2] + rows[3:])

    def test_all_histories_and_fields(self):
        cases = {mode: self.trace(mode) for mode in range(1, 9)}
        a, b, c, d, *remaining = cases.values()
        logs = rejoin.index(cases.values())
        self.assertEqual(logs, cases)
        for rows in ([a, b, c], [a, a, b, c, d], [a[:-1], b, c, d], [a[::-1], b, c, d],
                     [a[:1] + b[1:], b, c, d], [a + a[:1], b, c, d]):
            with self.assertRaises(SystemExit):
                rejoin.index(rows + remaining)
        bad = rejoin.controls(logs)
        self.assertEqual(len(set(bad)), len(bad))
        self.assertFalse(set(bad).intersection(logs.values()))
        for history in cases.values():
            for i, row in enumerate(history):
                for field, value in row._asdict().items():
                    wrong = 3 if field == 'launcher_stop' and value else value + 1
                    self.assertIn(rejoin.changed(history, i, **{field: wrong}), bad)

    def test_independent_and_model_inputs(self):
        def emit(*args, **kwargs):
            mode = {"native_first": 1, "native_later": 2, "rebuilt_first": 3,
                    "rebuilt_later": 4, "second_first": 5, "second_later": 6,
                    "invalidate_first": 7, "invalidate_later": 8}.get(args[3])
            if args[3] == "from_model":
                mode = {(0, "retain"): 1, (4, "retain"): 2, (0, "rebuild"): 3,
                        (4, "rebuild"): 4, (0, "recover"): 5, (4, "recover"): 6,
                        (0, "invalidate"): 7, (4, "invalidate"): 8}[args[5]]
            return "ETNA " + json.dumps(self.raw(mode, extra=2))

        with patch.object(rejoin, "run_case", side_effect=emit) as run:
            for driven in (True, False):
                schedules = {i: self.trace(i) for i in range(1, 9)} if driven else None
                self.assertEqual(set(rejoin.observe(Path("."), "test", {}, schedules)),
                                 set(range(1, 9)))
            self.assertEqual([call.args[3] for call in run.call_args_list],
                             ["from_model"] * 8 + ["native_first", "native_later",
                                                   "rebuilt_first", "rebuilt_later",
                                                   "second_first", "second_later",
                                                   "invalidate_first", "invalidate_later"])
            self.assertEqual([call.args[5] for call in run.call_args_list],
                             [(prefix, action) for action in ("retain", "rebuild", "recover",
                                                              "invalidate")
                              for prefix in (0, 4)] + [None] * 8)
        with patch.object(rejoin, "run_case", return_value="ETNA " + json.dumps(self.trace(2))):
            with self.assertRaises(SystemExit):
                rejoin.observe(Path("."), "test", {}, {1: self.trace(1)})
