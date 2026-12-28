"""The live proof comparison must see every request, outcome and pressure sample."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from proof_service import DRIVEN, NATIVE, Row, actions, index, stage_network


def sample(transient, early):
    data = [(1, 0, 0)]
    if transient:
        data.extend(((2, 0, 2), (3, 0, 2)))
    data.extend(((2, 0, 2), (4, 0, 2)))
    if not early:
        data.extend(((2, 0, 1), (4, 0, 1), (5, 0, 0)))
    data.extend(((6, 0, 2), (7, 0, 0), (8, 0, 0)))
    if not early:
        data.append((9, 0, 0))
    data.extend(((2, 2, 4), (4, 2, 4)))
    return tuple(Row(transient, early, event, p, h, 0, 0, 0, 0, 0, 0, 0)
                 for event, p, h in data)


class ProofServiceTest(unittest.TestCase):
    def test_drivers_only_take_worker_and_rival_choices(self):
        model = index([sample(*key) for key in DRIVEN], DRIVEN)
        self.assertEqual(actions(model), sorted(DRIVEN))
        self.assertEqual(set(DRIVEN) | set(NATIVE), {(0, 1), (0, 0), (1, 0), (1, 1)})
        self.assertFalse(set(DRIVEN) & set(NATIVE))

    def test_missing_or_duplicate_execution(self):
        logs = [sample(*key) for key in NATIVE]
        for batch in ([], logs[:1], logs + logs[:1], [(), *logs]):
            with self.assertRaises(SystemExit):
                index(batch, NATIVE)

    def test_dropped_attempt_or_mixed_input(self):
        key = (1, 0)
        rows = sample(*key)
        for log in (rows[:1]+rows[3:], rows[:-1], rows[:-1]+(rows[-1]._replace(early=1),)):
            with self.assertRaises(SystemExit):
                index([log], {key})

    def test_exhaustion_needs_external_restart_after_rival_progress(self):
        rows = sample(0, 0)
        index([rows], {(0, 0)})
        for log in (rows[:-3] + rows[-2:], rows[:-3] + (rows[-3]._replace(event=8),)
                    + rows[-2:], (rows[-3],) + rows[:-3] + rows[-2:]):
            with self.assertRaises(SystemExit):
                index([log], {(0, 0)})

    def test_require_recognized_disposable_anvil_config(self):
        with TemporaryDirectory() as tmp:
            src = Path(tmp) / "crates/test-harness/src"
            src.mkdir(parents=True)
            file = src / "anvil.rs"
            file.write_text('let configured = "31337";')
            with self.assertRaises(SystemExit):
                stage_network(Path(tmp))
            self.assertEqual(file.read_text(), 'let configured = "31337";')
