"""An incoming validator can miss a decision made by the old pair."""

import json
from pathlib import Path
import unittest
from unittest.mock import patch

import recovery_offline as offline


def history(depth=1, timing=1):
    late = int(timing != 0)
    pair = (12, 5, 3)[depth]
    phases = [0, 1, 2, 3, 4, 5, 7] if late else [0, 1, 2, 4, 5, 6, 7]
    rows = []
    for step, phase in enumerate(phases):
        c = [4 if timing == 3 else 5, 5, 6, 7, 6 + late, 6 + late, 7, 8][phase]
        h = c + 4 - int(phase in (3, 4) and late and depth != 2)
        disk = (8 if timing == 3 else 9) if phase < 5 else h
        signing = pair if h >= 11 else 3
        wait = (8, 1, 0)[depth] if phase == 3 else 0
        el = disk - int(timing == 2 and phase == 4)
        info = el if phase == 4 else 0
        rows.append(offline.Row(
            depth, timing, step, phase, 4 * c - 12, 4 * c - 14, (3, 1, 0)[depth],
            c, h, signing, pair if h > 9 else 3, pair if h >= 9 else 3,
            signing, (pair if h == 12 else 3) if h > 8 else 0,
            disk, disk - 4, pair if disk >= 9 else 3, el, info, 0 if 1 <= phase <= 3 else c,
            int(phase == 5), info - 4 if info else 0, (3 if info == 8 else pair) if info else 0,
            wait, 0, 9 if phase == 5 and timing == 2 else 0))
    return tuple(rows)


def wait(away=2, mask=1):
    sample = [[slot, 11, 0, mask, 0] for slot in range(4) if slot != away]
    return f"ETNA-WAIT {json.dumps([sample, sample])}\n"


def output(rows, markers="", roles="0 1 2 3"):
    sync = f"ETNA-SYNC {roles.split()[2]} {11 if rows[0].timing else 10} false false\n"
    handshake = ("9 9 9 0", "9 9 9 0", "8 9 9 9", "8 8 8 0")[rows[0].timing]
    handshake = f"ETNA-HANDSHAKE {roles.split()[2]} {handshake}\n"
    return (f"ETNA-WORKSPACE {Path('crates/lander').resolve()}\n{markers}"
            f"{sync}{handshake}ETNA-ROSTER {roles}\nETNA {json.dumps([r[:-3] for r in rows])}\n"
            "test result: ok. 1 passed; 0 failed; 0 ignored;\n")


class OfflineTest(unittest.TestCase):
    def test_each_schedule_and_both_sides_of_the_reopen_are_mandatory(self):
        grid = [history(d, t) for d in range(3) for t in range(4)]
        self.assertEqual(len(offline.index(grid)), 12)
        for i, rows in enumerate(grid):
            rest = grid[:i] + grid[i + 1:]
            for bad in [rest, grid + [rows], rest + [rows[::-1]]]:
                with self.assertRaises(SystemExit):
                    offline.index(bad)
            for k, row in enumerate(rows):
                shorter = rows[:k] + rows[k + 1:]
                numbered = tuple(r._replace(step=j) for j, r in enumerate(shorter))
                for new in (numbered, rows[:k] + (row._replace(phase=9),) + rows[k + 1:]):
                    with self.assertRaises(SystemExit):
                        offline.index(rest + [new])

    @patch.object(offline, "run_case")
    def test_native_and_driven_assignments(self, run):
        for depth in range(3):
            for timing in (0, 1, 2, 3):
                rows = history(depth, timing)
                for driven, slot, mapping in [(False, 2, "0 1 2 3"), (True, 1, "3 2 1 0")]:
                    markers = wait(slot, (8, 1)[depth]) if timing and depth < 2 else ""
                    run.return_value = output(rows, markers, mapping)
                    got = offline.observe(Path("."), "bin", {}, (depth, timing), driven=driven)
                    self.assertEqual(got, rows)
                    case, variable, schedule = run.call_args.args[-3:]
                    name = ("early", "late", "short", "miss")[timing] + "_" + ("keep", "replace_one", "replace_two")[depth]
                    self.assertEqual(case, "views::roster::offline::" + ("driven" if driven else name))
                    self.assertEqual(variable, "ETNA_JOINT_INPUTS")
                    self.assertEqual(schedule, [depth, timing] if driven else None)

    @patch.object(offline, "run_case")
    def test_missing_spurious_or_misattributed_wait(self, run):
        for rows, markers, mapping in [
            (history(), "", "0 1 2 3"), (history(), wait() * 2, "0 1 2 3"),
            (history(), wait(), "3 2 1 0"), (history(), wait(1), "0 1 2 3"),
            (history(2), wait(), "0 1 2 3"), (history(1, 0), wait(), "0 1 2 3"),
            (history(), wait(2, 4), "0 1 2 3"), (history(), wait(2, 8), "0 1 2 3"),
        ]:
            run.return_value = output(rows, markers, mapping)
            with self.assertRaises(SystemExit):
                offline.observe(Path("."), "bin", {}, rows[0][:2])
        for markers in ["ETNA-WAIT [\n", "ETNA-WAIT []\n",
                        wait().replace("1, 0]", "true, 0]")]:
            run.return_value = output(history(), markers)
            with self.assertRaises(SystemExit):
                offline.observe(Path("."), "bin", {}, (1, 1))

    def test_wait_evidence_covers_every_live_peer_twice(self):
        for sample in range(2):
            for slot in range(3):
                for field in range(5):
                    data = json.loads(wait().split(" ", 1)[1])
                    data[sample][slot][field] += 1
                    with self.subTest(sample=sample, slot=slot, field=field), self.assertRaises(SystemExit):
                        offline.wait_votes(f"ETNA-WAIT {json.dumps(data)}\n", 2, (1, 1))

    @patch.object(offline, "run_case")
    def test_exactly_one_sync_at_the_catchup_height_after_the_wait(self, run):
        text = output(history(), wait())
        sync = "ETNA-SYNC 2 11 false false\n"
        run.return_value = text.replace(sync, "ETNA-SYNC 2 11 true false\n")
        self.assertEqual(offline.observe(Path("."), "bin", {}, (1, 1)), history())
        for bad in ("", sync * 2, sync.replace("11", "10"), sync.replace("2 ", "1 "),
                    sync.replace("false false", "true true")):
            run.return_value = text.replace(sync, bad)
            with self.assertRaises(SystemExit):
                offline.observe(Path("."), "bin", {}, (1, 1))
        run.return_value = text.replace(wait() + sync, sync + wait())
        with self.assertRaises(SystemExit):
            offline.observe(Path("."), "bin", {}, (1, 1))

    @patch.object(offline, "run_case")
    def test_handshake_must_match_this_reopen_and_saved_comet_state(self, run):
        for timing, reply, saved, applied in ((1, 9, 9, 0), (2, 8, 9, 9), (3, 8, 8, 0)):
            rows = history(1, timing)
            text = output(rows, wait())
            sync = "ETNA-SYNC 2 11 false false\n"
            marker = f"ETNA-HANDSHAKE 2 {reply} {saved} {saved} {applied}\n"
            flip = 8 if saved == 9 else 9
            for bad in ("", marker * 2, marker.replace(" 2 ", " 1 "),
                        marker.replace(f" {reply} ", " 7 ", 1),
                        f"ETNA-HANDSHAKE 2 {reply} {flip} {saved} {applied}\n",
                        f"ETNA-HANDSHAKE 2 {reply} {saved} {flip} {applied}\n",
                        marker[:-2] + ("0\n" if applied else "9\n"), marker.rstrip() + " 0\n"):
                run.return_value = text.replace(marker, bad)
                with self.subTest(timing=timing, marker=bad), self.assertRaises(SystemExit):
                    offline.observe(Path("."), "bin", {}, (1, timing))
            run.return_value = text.replace(sync + marker, marker + sync)
            with self.assertRaises(SystemExit):
                offline.observe(Path("."), "bin", {}, (1, timing))
            for field in ("disk", "info"):
                changed = rows[:4] + (rows[4]._replace(**{field: 7}),) + rows[5:]
                run.return_value = output(changed, wait())
                with self.assertRaises(SystemExit):
                    offline.observe(Path("."), "bin", {}, (1, timing))

    @patch.object(offline, "run_case")
    def test_inputs_cannot_change_while_the_peer_is_away(self, run):
        rows = history()
        for altered in [history(0), rows[:3] + (rows[3]._replace(timing=2),) + rows[4:]]:
            run.return_value = output(altered, wait())
            with self.assertRaises(SystemExit):
                offline.observe(Path("."), "bin", {}, (1, 1))

    def test_same_count_can_hide_the_wrong_keys_and_wrong_waiter(self):
        rows = history()
        controls = list(offline.controls({(1, 1): rows}))
        self.assertEqual(len(set(controls)), len(controls))
        self.assertNotIn(rows, controls)
        for i, field, mask in [(2, "active", 12), (3, "prevotes", 8),
                               (4, "selected", 3), (-1, "prior", 3)]:
            changed = list(rows)
            changed[i] = rows[i]._replace(**{field: mask})
            self.assertIn(tuple(changed), controls)

    def test_short_el_preserves_the_saved_file_and_reopens_at_the_previous_height(self):
        for depth, selected in enumerate((12, 5, 3)):
            rows = history(depth, 2)
            reopened = rows[4]
            self.assertEqual((reopened.disk, reopened.anchor, reopened.selected), (9, 5, selected))
            self.assertEqual((reopened.info, reopened.open_anchor, reopened.open_keys), (8, 4, 3))
            self.assertEqual((reopened.target, rows[5].voters, rows[6].prior), (7, selected, selected))
            self.assertEqual([r.replayed for r in rows], [0, 0, 0, 0, 0, 9, 0])
            controls = set(offline.controls({(depth, 2): rows}))
            self.assertIn(rows[:5] + (rows[5]._replace(replayed=0),) + rows[6:], controls)
            for keys in (5, 6, 9, 10, 12):
                changed = rows[:4] + (reopened._replace(open_keys=keys),) + rows[5:]
                self.assertIn(changed, controls)

    @patch.object(offline, "run_case")
    def test_info_eight_does_not_identify_the_recovery_path(self, run):
        for timing, other in ((2, 3), (3, 2)):
            rows, substitute = history(1, timing), history(1, other)
            def handshake(text):
                return next(line for line in text.splitlines() if line.startswith("ETNA-HANDSHAKE "))
            # Both runs reopen at 8 and sign with A and C, but only one has saved 9.
            self.assertEqual(rows[4].info, substitute[4].info)
            self.assertEqual(rows[-1].prior, substitute[-1].prior)
            self.assertNotEqual(rows[5].replayed, substitute[5].replayed)
            text = output(rows, wait())
            changed = rows[:4] + (rows[4]._replace(disk=substitute[4].disk),) + rows[5:]
            for altered in [text.replace(handshake(text), handshake(output(substitute, wait()))),
                            output(changed, wait())]:
                run.return_value = altered
                with self.assertRaises(SystemExit):
                    offline.observe(Path("."), "bin", {}, (1, timing))

    def test_c_first_learns_the_new_list_during_catchup(self):
        for depth, pair in enumerate((12, 5, 3)):
            rows = history(depth, 3)
            self.assertEqual((rows[0].tip, rows[0].prior), (8, 0))
            self.assertEqual((rows[1].tip, rows[1].queued, rows[1].prior), (9, pair, 3))
            self.assertEqual([(r.disk, r.anchor, r.selected) for r in rows[:5]], [(8, 4, 3)] * 5)
            self.assertEqual((rows[4].target, rows[4].open_keys), (7, 3))
            self.assertEqual((rows[5].replayed, rows[5].selected, rows[-1].prior), (0, pair, pair))
            controls = set(offline.controls({(depth, 3): rows}))
            self.assertIn(rows[:5] + (rows[5]._replace(replayed=9),) + rows[6:], controls)

    def test_relabel_all_complete_runs(self):
        logs = offline.index(history(d, t) for d in range(3) for t in range(4))
        controls = list(offline.controls(logs))
        altered = set(controls)
        self.assertEqual(len(altered), len(controls))
        self.assertTrue(altered.isdisjoint(logs.values()))
        for plan, trace in logs.items():
            for other in logs:
                if other != plan:
                    relabeled = tuple(offline.Row(*other, *row[2:]) for row in trace)
                    self.assertTrue(relabeled in altered, (plan, other))

    def test_short_return_requires_the_same_wait_as_late(self):
        for plan in ((0, 2), (1, 2)):
            with self.assertRaises(SystemExit):
                offline.wait_votes("", 2, plan)
        with self.assertRaises(SystemExit):
            offline.wait_votes(wait(2, 1), 2, (2, 2))


if __name__ == "__main__":
    unittest.main()
