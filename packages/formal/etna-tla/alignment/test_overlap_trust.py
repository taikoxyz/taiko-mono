"""Keep original proof width, receipts and the restarted app observable."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

import overlap_trust as overlap


def sample(cut, early, late, *, reestimate=False):
    # Independent outcomes at the post-proof check, pending estimate and mining.
    steps = [1] + [8] * (late == 2) + [2] + [3] * early
    assert not reestimate or (cut == 1 and late == 2)
    steps += [7] * (late == 1 and cut == 2) + [9] * reestimate + [4, 5] + [6] * (1 - early)
    rows = []
    for event in steps:
        before = event in (1, 8)
        online = int(before or event == 6 or early and event != 2)
        after = event in (4, 5, 6)
        confirmed = 2 if event in (5, 6) else int(reestimate and event == 4)
        failed = int(event == 9 or after and (reestimate or cut == 2 and late == 2))
        receipts = failed + int(after and cut == 1)
        tip = 0 if before else 2 if after else cut
        outcome = {4: cut, 7: 3, 9: 4}.get(event, 0)
        attempts = int(event != 1 and (late == 2 or event == 7 or after and (late or cut == 1)))
        attempts += int(after and reestimate)
        rows.append(overlap.Row(cut, early, late, event, 2, tip, confirmed, int(after and cut == 1),
                                receipts, int(not before), 2 + confirmed, online, 2 + confirmed * online,
                                confirmed * online, attempts, outcome, failed))
    return tuple(rows)


class OverlapTrust(unittest.TestCase):
    def test_only_rival_tip_and_timing_drive_the_client(self):
        self.assertFalse(overlap.DRIVEN & overlap.NATIVE)
        self.assertEqual(overlap.DRIVEN | overlap.NATIVE,
                         {(a, b, c) for a in (1, 2) for b in (0, 1) for c in (0, 1, 2)})
        model = overlap.index([sample(*key) for key in overlap.DRIVEN], overlap.DRIVEN)
        self.assertEqual(overlap.actions(model),
                         [(1, 0, 1), (1, 0, 2), (1, 1, 0), (2, 0, 0), (2, 1, 1), (2, 1, 2)])
        self.assertEqual(sum(map(len, model.values())), 33)

    def test_both_sides_of_each_restart_and_retry_belong_to_one_history(self):
        inputs = {(1, 0, 1), (1, 1, 0), (2, 0, 0), (2, 1, 1)}
        a, b, c, d = [sample(*key) for key in sorted(inputs)]
        self.assertEqual([r.event for r in d], [1, 2, 3, 7, 4, 5])
        for bad in ([], [a], [a, a, b, c, d], [(), b, c, d], [a[:-1], b, c, d],
                    [a[::-1], b, c, d], [a, b[:2] + b[3:], c, d], [a, b, c[:-1], d],
                    [a, b, c, d[:-1] + (d[-1]._replace(early=0),)],
                    [a, b[:-1] + (b[-1]._replace(cut=2),), c, d],
                    [a, b, c, sample(2, 1, 0)], [a, b, c, d[:3] + d[4:]],
                    [a, b, c, d[:3] + (d[3]._replace(late=0),) + d[4:]],
                    [a, b, c, d[:3] + d[4:5] + d[3:4] + d[5:]]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                overlap.index(bad, inputs)

    def test_estimation_must_precede_the_rival_and_cannot_double_as_a_retry(self):
        for key in ((1, 0, 2), (2, 1, 2)):
            rows = sample(*key)
            self.assertEqual(overlap.index([rows], {key}), {key: rows})
            for bad in (rows[:1] + rows[2:], rows[:1] + rows[2:3] + rows[1:2] + rows[3:],
                        rows[:1] + (rows[1]._replace(event=7),) + rows[2:],
                        rows[:2] + rows[1:]):
                with self.subTest(bad=bad), self.assertRaises(SystemExit):
                    overlap.index([bad], {key})

    def test_only_the_first_receipt_selects_the_partial_landing_path(self):
        normal = {k: sample(*k) for k in overlap.DRIVEN}
        retry = sample(1, 0, 2, reestimate=True)
        exported = [*normal.values(), retry]
        paths = overlap.group(exported)
        self.assertEqual(overlap.actions(paths), sorted(overlap.DRIVEN))
        self.assertEqual(overlap.select(paths, normal), normal)
        key = 1, 0, 2
        actual = {**normal, key: retry}
        self.assertEqual(overlap.select(paths, actual), actual)
        # Never choose a trace by its final outcome or copy it from Rust.
        wrong = retry[:-1] + (retry[-1]._replace(parent=0),)
        self.assertEqual(overlap.select(paths, {**normal, key: wrong}), actual)
        for i in range(len(exported)):
            with self.subTest(i=i), self.assertRaises(SystemExit):
                overlap.group(exported[:i] + exported[i + 1:])
        with self.assertRaises(SystemExit):
            overlap.group(exported + [retry])
        with self.assertRaises(SystemExit):
            overlap.select(paths, {key: retry})
        for bad in (retry[:3] + retry[4:], retry[:3] + (retry[3]._replace(reverted=0),) + retry[4:],
                    retry[:3] + (retry[3]._replace(event=7),) + retry[4:]):
            with self.subTest(bad=bad), self.assertRaises(SystemExit):
                overlap.index([bad], {key})

    def test_require_a_real_retry_after_mining(self):
        driven = {k: sample(*k) for k in overlap.DRIVEN}
        native = {k: sample(*k) for k in overlap.NATIVE}
        with self.assertRaises(SystemExit):
            overlap.require_retry(driven, native)
        for early in (0, 1):
            logs = dict(driven if not early else native)
            logs[1, early, 2] = sample(1, early, 2, reestimate=True)
            if not early:
                overlap.require_retry(logs, native)
            else:
                overlap.require_retry(driven, logs)
                bad = list(overlap.controls(logs))
                retry = logs[1, 1, 2]
                during = next(row for row in retry if row.event == 4)
                self.assertEqual((during.included, during.finalized, during.head,
                                  during.el, during.trusted), (2, 1, 3, 3, 1))
                for tip in (0, 2):
                    skipped = during._replace(finalized=tip, head=tip + 2, el=tip + 2, trusted=tip)
                    self.assertIn(tuple(skipped if row.event == 4 else row for row in retry), bad)
                self.assertEqual(len(bad), len(set(bad)))
                self.assertFalse(set(logs.values()).intersection(bad))
                self.assertIn(tuple(r._replace(sends=1, attempts=1) if r.event in (4, 5, 6)
                                    else r for r in retry), bad)

    def test_control_histories_include_consistent_wrong_continuations(self):
        logs = {key: sample(*key) for key in overlap.NATIVE}
        bad = list(overlap.controls(logs))
        self.assertEqual(len(set(bad)), len(bad))
        self.assertFalse(set(bad).intersection(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], bad)
                for field, value in zip(row._fields, row):
                    changed = row._replace(**{field: value + 1})
                    self.assertIn(rows[:i] + (changed,) + rows[i+1:], bad)
        late, early, retry = logs[1, 0, 0], logs[2, 1, 0], logs[2, 0, 1]
        self.assertIn(tuple(r if r.event < 4 else r._replace(width=1) for r in late), bad)
        self.assertIn(tuple(r if r.event < 4 else r._replace(parent=0) for r in late), bad)
        self.assertIn(tuple(r if r.event < 4 else r._replace(sends=1) for r in early), bad)
        self.assertIn(tuple(r if r.event not in (3, 4) else r._replace(trusted=2)
                            for r in early), bad)
        self.assertIn(tuple(r if r.event < 4 else r._replace(attempts=0) for r in retry), bad)
        mined = logs[2, 0, 2]
        self.assertIn(tuple(r._replace(sends=0, reverted=0) for r in mined), bad)
        self.assertIn(tuple(r._replace(reverted=0) for r in mined), bad)

    def test_only_the_staged_lander_gets_the_already_locked_test_dependency(self):
        manifest = '[dependencies]\n[dev-dependencies]\n'
        project = '[[package]]\nname = "lander"\ndependencies = [\n "tokio",\n "tracing",\n]\n'
        other = project.replace('"lander"', '"other"')
        tower = '[[package]]\nname = "tower"\nversion = "0.5.3"\n'
        with TemporaryDirectory() as temp:
            root = Path(temp)
            target = root / "crates/lander/Cargo.toml"
            target.parent.mkdir(parents=True)
            lock = root / "Cargo.lock"
            for stale in (other + tower, project * 2 + tower, project, project + tower * 2):
                target.write_text(manifest)
                lock.write_text(stale)
                with self.subTest(stale=stale), self.assertRaises(SystemExit):
                    overlap.estimate_dependencies(root)
                self.assertEqual(lock.read_text(), stale)
                self.assertEqual(target.read_text(), manifest)
            lock.write_text(other + project + tower)
            overlap.estimate_dependencies(root)
            self.assertEqual(lock.read_text(), other + project.replace(' "tracing",', ' "tower",\n "tracing",') + tower)
            self.assertTrue(target.read_text().startswith(manifest + "tower = { workspace = true }"))
            with self.assertRaises(SystemExit):
                overlap.estimate_dependencies(root)
