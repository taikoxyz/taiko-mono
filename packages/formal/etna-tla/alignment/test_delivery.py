import tempfile
import unittest
from pathlib import Path

import delivery


def sample(height, sender, direct, missing=None):
    vote = 2 if height == 138 else 1
    members = 60 if vote == 2 else 15
    omitted = 1 << (missing if direct else sender) if not direct or missing is not None else 0
    ballot = members ^ omitted
    seats = omitted & 60
    return tuple(delivery.Row(height, sender, direct, stage, tip, tip - 12, vote, 3 - vote, vote,
                              1, int(direct or stage >= 3), int(stage >= 2),
                              int(stage >= 2 and bool(ballot & (1 << sender))),
                              ballot if stage >= 2 else 0, seats if stage >= 2 else 0,
                              int(stage in (2, 3) and bool(seats & (1 << sender))))
                 for stage, tip in enumerate([height, height + 1, height + 1, height + 2], 1))


class OnlineDelivery(unittest.TestCase):
    def test_every_outgoing_member_and_phase_is_sampled(self):
        all_runs = {key: sample(*key) for key in delivery.DRIVEN | delivery.NATIVE.keys()}
        self.assertEqual(len(all_runs), 8)
        self.assertEqual(delivery.index(all_runs.values(), set(all_runs)), all_runs)
        first, second = list(all_runs.values())[:2]
        for bad in ([], [()], [first[:-1]], [first, first], [first[::-1]],
                    [first[:2] + second[2:]], [first[1:]]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                delivery.index(bad, {first[0][:3]})

    def test_only_the_confirmed_signers_choose_a_path(self):
        logs = [sample(*key) for key in delivery.DRIVEN]
        for at, sender, immediate in delivery.DRIVEN:
            if immediate:
                logs.extend(sample(at, sender, 1, i) for i in range(2, 6) if at == 138)
                logs.extend(sample(at, sender, 1, i) for i in range(4) if at == 139)
        paths = delivery.group(logs)
        self.assertEqual(sum(map(len, paths.values())), 12)
        for bad in (logs[:-1], logs[1:], logs + logs[:1]):
            with self.assertRaises(SystemExit):
                delivery.group(bad)
        actual = {key: sample(*key) for key in delivery.DRIVEN}
        # Fast forwarding need not imply inclusion. The successor chooses
        # the path, leaving all derived EL observations to the comparison.
        key = (138, 4, 1)
        actual[key] = sample(*key, missing=4)
        self.assertEqual(delivery.select(paths, actual), actual)
        false = list(actual[key])
        false[1] = false[1]._replace(charged=0)
        wrong = {**actual, key: tuple(false)}
        self.assertNotEqual(delivery.select(paths, wrong), wrong)
        with self.assertRaises(SystemExit):
            delivery.select(paths, {k: v for k, v in actual.items() if k != key})

    def test_positive_controls_require_both_directions(self):
        driven = {k: sample(*k, missing=k[1]) for k in delivery.DRIVEN}
        native = {k: sample(*k) for k in delivery.NATIVE}
        delivery.require_contrast(driven, native)
        for k in delivery.NATIVE:
            if k[2]:
                with self.assertRaises(SystemExit):
                    delivery.require_contrast(driven, {**native, k: sample(*k, missing=k[1])})

    def test_controls_keep_other_votes_and_cover_the_release(self):
        runs = {key: sample(*key) for key in delivery.NATIVE}
        wrong = list(delivery.controls(runs))
        self.assertEqual(len(wrong), len(set(wrong)))
        self.assertFalse(set(wrong).intersection(runs.values()))
        for rows in runs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i + 1:], wrong)
                for name in ('signed', 'released', 'canonical', 'counted', 'ballot', 'charged', 'live'):
                    value = getattr(row, name)
                    changed = row._replace(**{name: value - 1 if value else 1})
                    self.assertIn(rows[:i] + (changed,) + rows[i + 1:], wrong, name)

    def test_only_add_a_test_reactor_to_the_staged_launcher(self):
        with tempfile.TemporaryDirectory() as tmp:
            launcher = Path(tmp) / "tools/etna-comet"
            launcher.mkdir(parents=True)
            path = launcher / "start.go"
            text = "cfg.DefaultDBProvider, node.DefaultMetricsProvider(config.Instrumentation), logger)"
            for bad in ("", text + "\n" + text):
                path.write_text(bad)
                with self.assertRaises(SystemExit):
                    delivery.stage_delay(Path(tmp))
                self.assertEqual(path.read_text(), bad)
            path.write_text(text)
            delivery.stage_delay(Path(tmp))
            self.assertEqual(path.read_text().replace(", delayAtHandover(config.RootDir)", ""), text)
            self.assertTrue((launcher / "delivery.go").is_file())
            with self.assertRaises(SystemExit):
                delivery.stage_delay(Path(tmp))
