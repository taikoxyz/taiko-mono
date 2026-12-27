"""Checks for the Forge-to-Rust observation boundary."""

import unittest
from unittest.mock import patch

from snapshot import (
    CUTS, EARLY, HEIGHTS, INPUTS, LATE, MODES, RAW_HEIGHTS, VOTES, Row, Vote, actions, check_recovery,
    observations, vote_histories,
)


def results():
    base = "0x" + "ab" * 32
    data = "0x" + "00" * (258 * 32)
    return {
        f"test_snapshot{mode}()": {
            "status": "Success",
            "decoded_logs": ["setup", *(f"SNAP {mode} {h} 1 124 {base} {data}" for h in RAW_HEIGHTS)],
        } for mode in MODES
    }


def votes():
    logs = {}
    for key in VOTES | CUTS:
        mode, *steps = key
        source = 7 + (mode - 7) % 4
        trace = []
        for step in steps:
            if step == 59:
                continue
            h = 53 if step in (56, 57, 58) else 54 if step in (60, 61, 62) else step
            checkpoint = max(41, h - 12)
            pin = {41: 101, 42: 103, 43: 104}[checkpoint]
            row = Vote(mode, step, h, h, source, *([0] * 7), 0, 40, checkpoint, pin, 12,
                       checkpoint + int(step > 55), checkpoint + int(step in (57, 58, 61, 62)),
                       checkpoint + int(step in (58, 62)), 0, int(step in (53, 54, 55, 56, 60)))
            if step == 45 and key in EARLY or step == 54 and key in LATE:
                if 11 <= mode <= 14 or 19 <= mode <= 22:
                    trace.append(trace[-1]._replace(step=59))
                    row = row._replace(calls=1)
                else:
                    trace.append(row._replace(step=59, comet=h - 1, blocked=0))
            trace.append(row)
        logs[key] = tuple(trace)
    return logs


class SnapshotTests(unittest.TestCase):
    def test_local_and_cold_agree_even_if_each_recovers_consistently(self):
        cold = votes()
        for schedules in (None, VOTES | CUTS):
            with patch("snapshot.replay", return_value=cold.values()) as run:
                self.assertEqual(vote_histories(None, schedules), cold)
                self.assertEqual([call.args[1:] for call in run.call_args_list], [
                    ("rotation::boundary", schedules), ("rotation::proposed", schedules),
                ])
        other = {key: tuple(row._replace(source=1) if row.app == 45 else row for row in trace)
                 for key, trace in cold.items()}
        check_recovery(other)
        with patch("snapshot.replay", side_effect=[cold.values(), other.values()]), \
                self.assertRaisesRegex(SystemExit, "Local proposal and cold decision"):
            vote_histories(None, None)

    def test_interruptions_preserve_the_uninterrupted_history(self):
        logs = votes()
        check_recovery(logs)
        for key in CUTS:
            cut = key[1:].index(59)
            fields = [(cut, field) for field in Vote._fields]
            for index, field in fields + [
                (cut + 1, "calls"), (cut + 1, "queued"), (-1, "signing"), (0, "checkpoint"),
                (-5, "blocked"), (-4, "included"), (-3, "final"), (-2, "matched"), (-1, "pin"),
            ]:
                with self.subTest(mode=key[0], field=field), self.assertRaises(SystemExit):
                    rows = list(logs[key])
                    row = rows[index]
                    rows[index] = row._replace(**{field: getattr(row, field) ^ 1})
                    check_recovery({**logs, key: tuple(rows)})

    def test_reopen_across_anchor_change(self):
        logs = votes()
        self.assertEqual((len(VOTES), len(EARLY), len(LATE)), (4, 8, 8))
        for key in LATE:
            i = key[1:].index(59)
            cut, resumed, following = logs[key][i:i + 3]
            self.assertEqual((cut.comet, cut.matched), (53, 42))
            expected = (53, 41, 101, 1) if key[0] <= 22 else (54, 42, 103, 0)
            self.assertEqual((cut.app, cut.checkpoint, cut.pin, resumed.calls), expected)
            self.assertEqual((resumed.blocked, following.calls, logs[key][-1].blocked), (1, 0, 1))

    def test_exact_raw_word_delivery(self):
        cases = observations(results())
        self.assertEqual(len(cases), 4)
        for mode, trace in zip(MODES, cases):
            self.assertEqual([row[:4] for row in trace], [(mode, h, 1, 124) for h in RAW_HEIGHTS])
            self.assertTrue(all(row[4] == "0x" + "ab" * 32 for row in trace))
            self.assertTrue(all(len(bytes.fromhex(row[5][2:])) == 258 * 32 for row in trace))

    def test_malformed_or_missing_rows(self):
        for change in ("wrong mode", "out of order", "invalid bit", "base", "short", "extra", "missing"):
            with self.subTest(change=change), self.assertRaises(SystemExit):
                data = results()
                logs = data["test_snapshot7()"]["decoded_logs"]
                if change == "missing":
                    logs.pop()
                elif change == "extra":
                    logs.append(logs[-1])
                elif change == "base":
                    logs[1] = logs[1].replace("ab" * 32, "ab" * 31)
                elif change == "short":
                    logs[1] = logs[1][:-64]
                else:
                    logs[1] = logs[1].replace("7 125 1 ", {
                        "wrong mode": "8 125 1 ", "out of order": "7 126 1 ",
                        "invalid bit": "7 125 2 ",
                    }[change])
                observations(data)

    def test_schedule_omits_observed_state(self):
        model = {key: [Row(key[0], h, int(h != 128), *([900] * 7)) for h in HEIGHTS]
                 for key in INPUTS}
        values = list(map(int, actions(model).split(",")))
        self.assertEqual(values, [x for mode in MODES for h in HEIGHTS
                                  for x in (mode, h, int(h != 128))])
