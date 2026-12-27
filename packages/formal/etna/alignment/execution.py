"""Compare decided-block EL retries and startup alignment with the pinned ABCI app."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import build_launcher, compare, stock_consensus, typed

ExecutionRow = namedtuple("ExecutionRow", "mode event height safe finalized reported disk pending el")
ParentRow = namedtuple("ParentRow", "mode event height safe finalized reported disk pending fatal")
ResumeRow = namedtuple("ResumeRow", "mode event app disk pending floor comet count")
WriteRow = namedtuple("WriteRow", "mode event app disk pending el fatal ready comet")


def index(histories, count=14):
    result = {}
    for trace in histories:
        if not trace or trace[0].event != 0 or any(row.mode != trace[0].mode for row in trace):
            raise SystemExit(f"Invalid execution history {trace}")
        mode = trace[0].mode
        if mode in result:
            raise SystemExit(f"Duplicate execution history for {mode}")
        result[mode] = trace
    if result.keys() != set(range(1, count + 1)):
        raise SystemExit(f"Expected execution modes 1 through {count}, got {sorted(result)}")
    return result


def controls(logs):
    def skip(mode, pos, count=1):
        trace = logs[mode]
        return trace[:pos] + trace[pos + count:]

    hot, cold, lost, twice = (logs[i] for i in range(1, 5))
    return [
        changed(hot, 1, safe=0),
        changed(hot, 1, finalized=40),
        changed(hot, -2, disk=45),
        changed(hot, -2, reported=45),
        changed(hot, -2, pending=0),
        changed(hot, -2, el=44),
        changed(hot, pending=45),
        changed(hot, disk=44),
        hot[:-1],
        skip(2, 1),  # Cold execution without newPayload.
        changed(cold, 1, height=44),
        skip(3, 2),  # Retry forkchoice without restoring the evicted block.
        changed(lost, 3, finalized=0),
        skip(4, 4, 2),
        changed(twice, 5, safe=44),
        skip(5, 2),  # Missing parent check after payload SYNCING.
        changed(logs[5], 2, height=45),
        skip(6, 2),
        skip(7, 3),
        changed(logs[8], 3, event=3, height=44),
        skip(9, 2),
        skip(10, 3),  # Another block at the right number cannot confirm the update.
        logs[11][:3] + logs[11][1:2] + logs[11][3:],  # Redundant update on exact match.
        changed(logs[11], 2, height=44),
        skip(12, 4),
        skip(13, 4),
        skip(14, 5),
    ]


def parent_controls(logs):
    def skip(mode, pos, count=1):
        trace = logs[mode]
        return trace[:pos] + trace[pos + count:]

    return [
        skip(1, 3),  # Payload SYNCING without a parent check.
        changed(logs[2], 3, height=45),
        skip(2, 4),  # FCU immediately after an inconclusive parent read.
        changed(logs[3], 4, fatal=0),
        logs[3][:-1],  # No check for persisted evidence on reopen.
        changed(logs[4], 4, fatal=1),
        changed(logs[4], 4, height=45),
        changed(logs[4], 4, pending=45),
        changed(logs[4], 4, disk=43),
        changed(logs[4], reported=44),  # Report the disk tip despite loss.
        changed(logs[4], disk=43),  # Erase durable state on alignment.
        skip(5, 7),  # Skip checking the historical state at 43.
        changed(logs[5], reported=43),
        changed(logs[6], 6, height=43),  # Read above the EL tip.
        changed(logs[7], reported=43),
        changed(logs[8], 6, height=43),
        changed(logs[8], 6, safe=44),
        changed(logs[8], 6, finalized=42),
        skip(8, 7, 3),  # Serve Info without checking the result of backfill.
        skip(9, 7),  # Retry a header read without refreshing the EL head.
        changed(logs[10], -2, fatal=0),
        changed(logs[10], fatal=0),
        skip(11, 4, 2),  # Treat the first transport error as loss.
        changed(logs[11], 6, event=7, fatal=1),
        changed(logs[12], reported=43),
        changed(logs[13], disk=42),
        changed(logs[14], reported=43),
        skip(15, 8),  # Backfill without a sync request.
        skip(16, 9, 2),  # Skip the retry after a second unavailable read on restart.
        changed(logs[17], 6, fatal=1),  # Loss alone cannot record the later contradiction.
    ]


def resume_controls(logs):
    one, pruned, two, restored, empty, retry = (logs[i] for i in range(1, 7))
    return [
        changed(one, 1, pending=45),
        changed(one, 2, app=44),
        changed(pruned, 2, app=43),
        changed(pruned, 3, pending=44),
        changed(pruned, 4, disk=43),
        pruned[:4] + pruned[5:],  # Skip Commit(43).
        pruned[:5] + pruned[3:],  # Execute the same retained height twice.
        changed(two, 6, floor=42),
        changed(two, -4, disk=45),
        changed(two, -4, floor=42),
        changed(two, -3, floor=40),
        changed(two, -3, pending=45),
        changed(two, -2, count=2),
        changed(restored, -2, count=0),
        changed(restored, -2, comet=44),
        changed(empty, 2, app=42),
        changed(retry, count=1),
        changed(logs[7], 1, count=1),
        changed(logs[8], -3, app=44),
        changed(logs[9], -2, count=1),
        logs[10][:-1],
        changed(logs[11], comet=44),
        logs[12][:-2] + logs[12][-1:],
    ]


def interrupted_controls(logs):
    bad = []
    for trace in logs.values():
        stop = next(i for i, row in enumerate(trace) if row.event == 7)
        info = trace[stop + 1]
        # Count the failed call as a completed block, or open at the wrong height.
        bad.append(changed(trace, stop, count=trace[stop].count + 1))
        bad.append(changed(trace, stop + 1, app=info.app + (1 if info.app < 45 else -1)))
    saved, lost = logs[11], logs[12]
    extra_calls = tuple(row._replace(mode=saved[0].mode) for row in lost[-4:-2])
    return bad + [
        changed(logs[1], 4, pending=0),             # Discard the pending prefix too early.
        changed(logs[3], 5, disk=43),               # Replaying 43 truncated the store.
        changed(logs[5], 7, pending=44),             # Keep pending state on reopen.
        changed(logs[7], 7, comet=45),               # Advance Comet during prefix replay.
        changed(logs[9], 8, floor=42),               # Prune before the first Commit at 45.
        changed(saved, -2, count=0),                 # Omit the saved-response replay.
        saved[:-2] + extra_calls + saved[-2:],       # Re-execute despite Info at 45.
        lost[:-4] + lost[-2:],                       # Skip the app after losing the EL tip.
        changed(lost, -5, disk=44),                  # Roll back an acknowledged Commit.
        changed(lost, -4, floor=40),                 # Restore already pruned heights.
        changed(lost, -4, pending=0),                # Lose the new pending state.
        lost[:-1],                                   # Skip the idempotence check.
    ]


def write_controls(logs):
    bad = []
    for mode, trace in logs.items():
        # A poll adds a row at a different point in each cold replay.
        events = {row.event: i for i, row in enumerate(trace)}
        finalize = events[6]
        bad.extend([
            changed(trace, 2, disk=45),  # FinalizeBlock alone wrote the state.
            changed(trace, 3, app=45),
            changed(trace, 3, pending=0),
            changed(trace, 3, el=44),
            changed(trace, 3, fatal=1),
            changed(trace, 4, comet=45),
            trace[:4] + trace[5:],  # No confirmation of launcher exit.
            changed(trace, events[5], app=45),
            trace[:finalize] + trace[finalize + 1:],  # Skip replay FinalizeBlock.
            changed(trace, events[7], disk=44),
            changed(trace, -1, comet=44),
        ])
        if mode >= 4:
            poll = events[10]
            # A valid replay for another timing must fail under this setup.
            other = logs[mode + 1 if mode < 7 else 4]
            bad.extend([
                trace[:1] + tuple(row._replace(mode=mode) for row in other[1:]),
                trace[:poll] + trace[poll + 1:],
                changed(trace, poll, ready=0),
                changed(trace, poll + 1, ready=0),
                changed(trace, poll, pending=0 if trace[poll].pending else 45),
                changed(trace, poll, disk=44 if trace[poll].disk == 45 else 45),
            ])
            if mode > 4:
                bad.append(changed(trace, poll - 1, ready=1))  # Ready before the poll.
    return bad + [
        changed(logs[1], 5, pending=0), changed(logs[1], 5, ready=0),
        changed(logs[2], 5, pending=45), changed(logs[2], 5, ready=1),
        changed(logs[3], 5, pending=0), changed(logs[3], 5, fatal=1),
        changed(logs[3], 5, disk=45), logs[3][:5] + logs[3][6:],
    ]


def verify(jar, client, scenario, test, row_type, modes, inputs, negative, traces, *,
           entry="replay", module="ExecutionTrace"):
    model = index(tlc(jar, scenario, module=module, row_type=row_type), modes)

    def observe(schedules):
        logs = replay(client, f"restart::{test}::{entry}", schedules, ignored=test in {"resume", "write"})
        return index((typed(rows, row_type) for rows in logs), modes)

    independent = observe(None)
    # Send only the initial conditions and scheduled external actions.
    actual = observe([(mode, *trace[0][2:2 + inputs]) for mode, trace in model.items()])
    compare(jar, scenario, module, row_type, model, actual, independent,
            negative, traces, setup_rows=1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of the client")
    parser.add_argument("--traces", action="store_true", help="print independent client observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna ABCI decided-block execution at {revision}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        verify(jar, client, "ExecutionRetry", "execution", ExecutionRow, 14, 4, controls, args.traces)
        verify(jar, client, "ParentRecovery", "parent", ParentRow, 17, 2, parent_controls, args.traces)
        stock_consensus(client / "tools/etna-comet", "--pin-only")
        build_launcher(client, extra=("resume_test.go", "write_test.go"))
        verify(jar, client, "ParentReplay", "resume", ResumeRow, 12, 2, resume_controls, args.traces)
        verify(jar, client, "ReplayRestart", "resume", ResumeRow, 12, 3, interrupted_controls,
               args.traces, entry="interrupted")
        verify(jar, client, "CommitStorage", "write", WriteRow, 7, 3, write_controls,
               args.traces, module="WriteTrace")


if __name__ == "__main__":
    main()
