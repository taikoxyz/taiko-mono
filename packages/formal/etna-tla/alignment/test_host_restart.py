"""Account separately for Runner deadlines, surviving host tasks and rival coverage."""

import unittest
from unittest.mock import patch

import host_restart as host


def sample(cold, covered):
    progress = (2, 2, 4, 2, 1)
    stopped = (0, 0, 2, 0, 1)
    landed = (2, 0, 2, 0, 1)
    rows = [host.Row(cold, covered, 1, 0, 0, 0, 0, 0, 0, 0, *stopped, 0)]
    for event in (2, 3, 4):
        rows.append(host.Row(cold, covered, event, 1, 1, 0, 0, 0,
                             3 if event == 3 else 0, 0, *stopped, 1 if event < 4 else 1-cold))
    if covered:
        rows.append(host.Row(cold, covered, 5, 1, 1, 0, 0, 1, 0, 0, *landed, 0))
    elif cold:
        rows.append(host.Row(cold, covered, 6, 2, 2, 0, 0, 0, 0, 1, *stopped, 1))
    counts = (2-covered, 1+cold*(1-covered), 1-covered, 1-covered, covered)
    rows.append(host.Row(cold, covered, 7, *counts, 1+covered, 1-covered, *landed, 0))
    rows.append(host.Row(cold, covered, 8, *counts, 0, 0, *progress, 0))
    return tuple(rows)


class HostRestartTest(unittest.TestCase):
    def test_covered_batches_still_distinguish_host_state_before_reply_release(self):
        warm, cold = sample(0, 1), sample(1, 1)
        self.assertEqual([r.running for r in warm], [0, 1, 1, 1, 0, 0, 0])
        self.assertEqual([r.running for r in cold], [0, 1, 1, 0, 0, 0, 0])
        self.assertIn(tuple(r._replace(cold=0) for r in cold),
                      list(host.controls({(0, 1): warm})))

    def test_check_the_shared_poll_rule_as_well_as_the_harness(self):
        sources = host.sources()
        for name in ("LanderStep.tla", "PressureSteps.tla", "HostRestartTrace.tla",
                     "HostRestartTrace.cfg", "host_restart.rs", "proof_success.rs",
                     "service_worker.rs", "proof_service.rs", "devnet.py"):
            with self.subTest(file=name):
                path = host.HERE / name
                self.assertEqual(sources[path], path.read_bytes())

    def test_cross_both_decisions_without_passing_the_result_to_rust(self):
        cases = {(i, j) for i in range(2) for j in range(2)}
        self.assertEqual(host.DRIVEN | host.NATIVE, cases)
        self.assertFalse(host.NATIVE & host.DRIVEN)
        logs = host.index([sample(*key) for key in cases])
        self.assertEqual(sum(map(len, logs.values())), 27)
        with patch("host_restart.run_case", return_value="output") as run_case, \
                patch("host_restart.parse") as parse:
            from pathlib import Path
            client = Path("client")
            for inputs in (None, logs):
                selected = host.NATIVE if inputs is None else host.DRIVEN
                parse.return_value = [logs[key] for key in selected]
                self.assertEqual(set(host.observe(client, "bin", {}, inputs)), selected)
                self.assertEqual(run_case.call_args.args[5],
                                 None if inputs is None else sorted(selected))

    def test_require_the_cut_at_deadline_then_coverage_or_reexecution(self):
        logs = {key: sample(*key) for key in host.DRIVEN | host.NATIVE}
        for key, rows in logs.items():
            rest = [value for k, value in logs.items() if k != key]
            with self.subTest(key=key):
                for broken in (rest, [*rest, rows, rows], [*rest, ()]):
                    with self.assertRaises(SystemExit):
                        host.index(broken)
                for i in range(len(rows)):
                    other = rows[i]._replace(cold=1-key[0])
                    for splice in ((), (other,), (rows[i], rows[i])):
                        with self.assertRaises(SystemExit):
                            host.index([*rest, rows[:i] + splice + rows[i+1:]])
                for i in range(1, len(rows)):
                    with self.assertRaises(SystemExit):
                        host.index([*rest, rows[:i-1] + (rows[i], rows[i-1]) + rows[i+1:]])

    def test_controls_cannot_silently_reuse_a_lost_task_or_retry_a_covered_job(self):
        logs = {key: sample(*key) for key in host.NATIVE}
        changes = list(host.controls(logs))
        self.assertEqual(len(changes), len(set(changes)))
        self.assertTrue(set(changes).isdisjoint(logs.values()))
        for rows in logs.values():
            for i, row in enumerate(rows):
                self.assertIn(rows[:i] + rows[i+1:], changes)
                for field in row._fields:
                    updated = row._replace(**{field: getattr(row, field) + 1})
                    self.assertIn(rows[:i] + (updated,) + rows[i+1:], changes)
            # The alternative host can lead to the same receipt via different work.
            other = sample(1-rows[0].cold, rows[0].covered)
            if not rows[0].covered:
                self.assertIn(tuple(r._replace(cold=rows[0].cold) for r in other), changes)
            else:
                self.assertIn(tuple(r._replace(calls=2) if r.event >= 7 else r for r in rows),
                              changes)
