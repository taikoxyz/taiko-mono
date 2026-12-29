"""Check the schedule boundary of the single-flight lander comparison."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import resubmit


def shape(key):
    _, rounds, route = key
    events = [1, 2] + [3] * rounds
    if route:
        events += [4, 5]
    if route in (2, 3, 4):
        events.append(10)
    events += [6, 7, 8, 9]
    # The cumulative refusal count distinguishes successive ticks.
    tail = [0] * (len(resubmit.Row._fields) - 6)
    return tuple(resubmit.Row(*key, e, 0, events[:i+1].count(3), *tail)
                 for i, e in enumerate(events))


class ResubmissionTest(unittest.TestCase):
    def test_peer_reuses_the_first_network_and_the_pinned_startup(self):
        with TemporaryDirectory() as temp:
            client = Path(temp)
            source = client / "crates/test-harness/src/anvil.rs"
            source.parent.mkdir(parents=True)
            original = """impl StandaloneAnvil {
    pub async fn start() -> Result<Self> {
        let name = unique_name();
        let mut docker = DockerEnv::create(format!("{suffix}-net")).await?;
        let provider = docker.run(name, image).await?;
        Ok(Self { http, provider, docker, stopped: false })
    }
}
"""
            source.write_text(original)
            resubmit.stage_peer(client)
            staged = source.read_text()
            self.assertTrue(staged.startswith(original))
            self.assertEqual(staged.count("DockerEnv::create"), 1)
            for snippet in ("unique_name()", "docker.run(name, image)"):
                self.assertEqual(staged.count(snippet), 2)
            self.assertIn("&mut self.docker", staged)
            for malformed in (staged, original * 2, original.replace("create(", "new("),
                              original.replace("stopped: false", "stopped: true")):
                source.write_text(malformed)
                with self.assertRaisesRegex(SystemExit, "standalone Anvil"):
                    resubmit.stage_peer(client)
                self.assertEqual(malformed, source.read_text())

    def test_directions_cover_every_pair_of_inputs(self):
        self.assertEqual(resubmit.GRID, {(h, n, d) for h in (0, 2)
                                         for n in (0, 1, 2) for d in (0, 1, 2, 3, 4)})
        self.assertFalse(resubmit.DRIVEN & resubmit.NATIVE)
        self.assertEqual(resubmit.GRID, resubmit.DRIVEN | resubmit.NATIVE)
        for keys in (resubmit.DRIVEN, resubmit.NATIVE):
            self.assertEqual(len(keys), 15)
            for i in range(3):
                pairs = {key[:i]+key[i+1:] for key in keys}
                self.assertEqual(pairs, {key[:i]+key[i+1:] for key in resubmit.GRID})

    def test_check_all_observations_including_second_estimate_and_eviction(self):
        histories = [shape(key) for key in resubmit.GRID]
        resubmit.index(histories)
        for bad in (histories[1:], histories + histories[:1], [()]):
            with self.assertRaises(SystemExit):
                resubmit.index(bad)
        for rows in histories:
            key = rows[0][:3]
            for i, row in enumerate(rows):
                for bad in (rows[:i] + rows[i+1:], rows[:i] + (row,) + rows[i:],
                            rows[:i] + (row._replace(prefix=7),) + rows[i+1:]):
                    with self.subTest(key=key, i=i), self.assertRaises(SystemExit):
                        resubmit.index([bad], {key})

    def test_pool_selection_must_be_after_both_broadcasts_and_before_mining(self):
        for route in (2, 3, 4):
            key = (0, 0, route)
            rows = shape(key)
            self.assertEqual([r.event for r in rows], [1, 2, 4, 5, 10, 6, 7, 8, 9])
            for j in (3, 5):
                bad = list(rows)
                bad[j], bad[4] = bad[4], bad[j]
                with self.assertRaisesRegex(SystemExit, "Incomplete resubmission"):
                    resubmit.index([bad], {key})
        # The old single-pool timings never supply a selection or second endpoint.
        for route in (0, 1):
            key = (2, 1, route)
            rows = shape(key)
            bad = rows[:-4] + (rows[0]._replace(event=10),) + rows[-4:]
            with self.assertRaisesRegex(SystemExit, "Incomplete resubmission"):
                resubmit.index([bad], {key})

    def test_receipt_controls_preserve_the_premine_observation_and_hide_neither_hash(self):
        for route, selected, other in [(2, 1, 2), (3, 2, 1), (4, 2, 2)]:
            key = (2, 1, route)
            rows = shape(key)
            rows = resubmit.changed(rows, 5, pool=selected, peer_pool=other, peer_pending=4, polled=3)
            rows = rows[:-4] + tuple(r._replace(receipt=selected, nonce=1, paid=1, included=4)
                                     for r in rows[-4:])
            bad = list(resubmit.controls({key: rows}))
            self.assertNotIn(rows, bad)
            self.assertEqual(len(bad), len(set(bad)))
            for mask in (1, 2):
                self.assertIn(resubmit.changed(rows, 5, polled=mask), bad)
            for change in (dict(receipt=3-selected), dict(nonce=2, paid=2)):
                wrong = rows[:-4] + tuple(r._replace(**change) for r in rows[-4:])
                self.assertIn(wrong, bad)

    def test_native_receives_no_schedule_and_driven_only_gets_inputs(self):
        model = {key: shape(key) for key in resubmit.GRID}
        for native in (False, True):
            keys = resubmit.NATIVE if native else resubmit.DRIVEN
            with patch.object(resubmit, "run_case") as run, patch.object(resubmit, "parse") as parse:
                parse.return_value = [model[key] for key in keys]
                resubmit.observe(Path("client"), "binary", {}, None if native else model)
                self.assertEqual(run.call_args.args[-1], None if native else sorted(keys))
                parse.return_value = list(model.values())
                with self.assertRaises(SystemExit):
                    resubmit.observe(Path("client"), "binary", {}, None if native else model)
        with self.assertRaises(SystemExit):
            resubmit.observe(Path("client"), "binary", {}, {})

    def test_different_receipt_or_duplicate_payment_with_same_tip(self):
        key = (2, 2, 1)
        rows = tuple(row._replace(receipt=2, nonce=1, paid=1, included=4)
                     if row.event >= 6 else row for row in shape(key))
        bad = list(resubmit.controls({key: rows}))
        self.assertNotIn(rows, bad)
        self.assertEqual(len(set(bad)), len(bad))
        for change in (dict(receipt=1), dict(nonce=2, paid=2)):
            wrong = tuple(row._replace(**change) if row.event >= 6 else row for row in rows)
            self.assertIn(wrong, bad)
        for i in range(len(rows)):
            self.assertIn(rows[:i]+rows[i+1:], bad)
            for field in resubmit.Row._fields[4:]:
                self.assertIn(resubmit.changed(rows, i, **{field: getattr(rows[i], field) ^ 1}), bad)


if __name__ == "__main__":
    unittest.main()
