"""Regression checks for exporting and comparing decided-block histories."""

import unittest
from pathlib import Path
from unittest.mock import patch

import check
from execution import (ExecutionRow, ParentRow, ResumeRow, WriteRow, index, interrupted_controls,
                       verify, write_controls)


class ExecutionTests(unittest.TestCase):
    def test_sany_checks_every_projection_even_if_it_exits_zero(self):
        names = sorted(path.stem for path in check.HERE.glob("*Trace.tla"))
        lines = [f"Semantic processing of module {name}" for name in names]

        def observe(command, cwd, **kwargs):
            self.assertEqual(command[command.index("tla2sany.SANY") + 1:],
                             [f"{name}.tla" for name in names])
            self.assertTrue(Path(cwd, "Etna.tla").is_file())
            self.assertTrue(Path(cwd, "TraceData.tla").is_file())
            self.assertTrue(Path(cwd, "WaitInputs.tla").is_file())
            return "\n".join(lines)

        sources = {"Etna.tla": b""}
        with patch.object(check, "run", side_effect=observe):
            check.check_modules(Path("tools.jar"), sources)
            lines.insert(1, "Semantic errors:\nOperator Boundary already defined or declared.")
            with self.assertRaisesRegex(SystemExit, "Operator Boundary"):
                check.check_modules(Path("tools.jar"), sources)
            lines.pop(1)
            lines.pop()
            with self.assertRaisesRegex(SystemExit, names[-1]):
                check.check_modules(Path("tools.jar"), sources)

    def test_exports_use_private_jvm_directories(self):
        directories = set()

        def observe(command, cwd):
            self.assertTrue(Path(cwd, "TraceData.tla").is_file())
            self.assertTrue(Path(cwd, "WaitInputs.tla").is_file())
            self.assertIn(f"-Djava.io.tmpdir={cwd}", command)
            directories.add(cwd)
            return "Model checking completed. No error has been found."

        with patch.object(check, "run", side_effect=observe):
            for scenario, module in [("ExecutionRetry", "ExecutionTrace"), ("StateSync", "SyncTrace")]:
                check.tlc(Path("tools.jar"), scenario, module=module)
        self.assertEqual(len(directories), 2)

    def test_mode_coverage_and_setup(self):
        rows = [(ExecutionRow(mode, 0, 0, 0, 0, 0, 0, 0, 0),) for mode in range(1, 15)]
        self.assertEqual(len(index(rows)), 14)
        for bad in [rows[:-1], rows + [rows[0]], [rows[0] + rows[1], *rows[1:]],
                    [(rows[0][0]._replace(event=1),), *rows[1:]]]:
            with self.assertRaises(SystemExit):
                index(bad)

    def test_parent_replay_receives_only_the_inputs(self):
        setup = ParentRow(1, 0, 3, 2, 0, 0, 0, 0, 0)
        outcome = ParentRow(1, 11, 0, 0, 0, 42, 44, 0, 0)
        trace = (setup, outcome)
        with patch("execution.tlc", return_value={trace}), \
                patch("execution.replay", return_value=[trace]) as replay, \
                patch("execution.compare") as compare:
            verify(None, None, "ParentRecovery", "parent", ParentRow, 1, 2, None, False)
        self.assertEqual([call.args[2] for call in replay.call_args_list], [None, [(1, 3, 2)]])
        self.assertEqual(compare.call_args.args[5], {1: trace})
        self.assertEqual(compare.call_args.args[6], {1: trace})

    def test_handshake_selects_its_own_replay_start_and_count(self):
        setup = ResumeRow(1, 0, 5, 2, 0, 0, 0, 0)
        end = ResumeRow(1, 5, 45, 45, 0, 42, 45, 3)
        with patch("execution.tlc", return_value={(setup, end)}), \
                patch("execution.replay", return_value=[(setup, end)]) as replay, \
                patch("execution.compare"):
            verify(None, None, "ParentReplay", "resume", ResumeRow, 1, 2, None, False)
        self.assertEqual([call.args for call in replay.call_args_list], [
            (None, "restart::resume::replay", None),
            (None, "restart::resume::replay", [(1, 5, 2)]),
        ])
        self.assertTrue(all(call.kwargs["ignored"] for call in replay.call_args_list))

    def test_interruption_exports_only_height_side_and_el_loss(self):
        setup = ResumeRow(1, 0, 45, 1, 1, 0, 0, 0)
        info = ResumeRow(1, 2, 44, 45, 0, 42, 0, 0)
        with patch("execution.tlc", return_value={(setup, info)}), \
                patch("execution.replay", return_value=[(setup, info)]) as replay, \
                patch("execution.compare"):
            verify(None, None, "ReplayRestart", "resume", ResumeRow, 1, 3, None, False,
                   entry="interrupted")
        self.assertEqual([call.args for call in replay.call_args_list], [
            (None, "restart::resume::interrupted", None),
            (None, "restart::resume::interrupted", [(1, 45, 1, 1)]),
        ])
        self.assertTrue(all(call.kwargs["ignored"] for call in replay.call_args_list))

    def test_failed_write_exports_only_restart_probe_and_poll_timing(self):
        schedules = [(1, 0, 0, 0), (2, 1, 0, 0), (3, 0, 1, 0),
                     (4, 1, 0, 4), (5, 1, 0, 5), (6, 1, 0, 6), (7, 1, 0, 7)]
        traces = {
            (WriteRow(mode, 0, cold, probe, poll, 0, 0, 0, 0),
             WriteRow(mode, 4, 44, 44, 45, 45, 0, 1, 44))
            for mode, cold, probe, poll in schedules
        }
        with patch("execution.tlc", return_value=traces) as tlc, \
                patch("execution.replay", return_value=traces) as replay, \
                patch("execution.compare") as compare:
            verify(None, None, "CommitStorage", "write", WriteRow, 7, 3, None, False, module="WriteTrace")
        self.assertEqual(tlc.call_args.kwargs["module"], "WriteTrace")
        self.assertEqual(compare.call_args.args[2], "WriteTrace")
        self.assertEqual(replay.call_args_list[0].args, (None, "restart::write::replay", None))
        self.assertCountEqual(replay.call_args_list[1].args[2], schedules)
        self.assertTrue(all(call.kwargs["ignored"] for call in replay.call_args_list))

    def test_write_controls_target_the_same_calls_across_poll_timings(self):
        logs = {}
        for mode in range(1, 8):
            poll = mode if mode >= 4 else 0
            events = list(range(9))
            if poll:
                events.insert(poll + 1, 10)
            elif mode == 3:
                events.insert(5, 9)
            logs[mode] = tuple(WriteRow(mode, e, 44, 44, poll if e == 0 else 0, 45, 0, 1, 0)
                               for e in events)
        bad = write_controls(logs)
        for trace in bad:
            self.assertEqual(trace[0], logs[trace[0].mode][0])
            self.assertEqual({row.mode for row in trace}, {trace[0].mode})
        for mode in range(4, 8):
            trace = logs[mode]
            for omitted in (6, 10):
                self.assertIn(tuple(row for row in trace if row.event != omitted), bad)
        shifted = logs[4][:1] + tuple(row._replace(mode=4) for row in logs[5][1:])
        self.assertIn(shifted, bad)

    def test_interrupted_controls_keep_the_setup_and_mode(self):
        # Only mode 11 uses the saved response without new ABCI calls.
        logs = {}
        for m in range(1, 13):
            events = [0, 1, 2, 3, 4, 3, 4, 3, 4, 7, 2]
            if m != 11:
                events.extend([3, 4])
            logs[m] = tuple(ResumeRow(m, e, 45, 45, 0, 42, 0, 0) for e in events + [5, 6])
        bad = interrupted_controls(logs)
        for trace in bad:
            self.assertEqual(trace[0], logs[trace[0].mode][0])
            self.assertEqual({row.mode for row in trace}, {trace[0].mode})
        calls = tuple(row._replace(mode=11) for row in logs[12][-4:-2])
        self.assertIn(logs[11][:-2] + calls + logs[11][-2:], bad)
        self.assertIn(logs[12][:-4] + logs[12][-2:], bad)


if __name__ == "__main__":
    unittest.main()
