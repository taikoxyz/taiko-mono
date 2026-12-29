"""Compare restarts with the Rust ABCI app, etna-comet launcher and stock CometBFT."""

import argparse
import json
import os
import shutil
import sys
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import index, replay, stage

Row = namedtuple("Row", "mode step head phase target gate disk reply")
RestoreRow = namedtuple("RestoreRow", "mode step head phase target gate disk owner handshake")
CrashRow = namedtuple("CrashRow", (*RestoreRow._fields, "comet", "finalized", "commits"))
OwnerRow = namedtuple("OwnerRow", "mode step head phase target disk owner event query info")
WalRow = namedtuple("WalRow", "mode step lock vote precommit request reply queued")


def endings(mode):
    # Original stores can retry a vote, possibly after a refusal. Only a
    # saved precommit permits the earlier-step test.
    if mode < 30:
        return [(3, 5), (3, 6, 5)] + ([(3, 7, 5)] if mode % 10 == 2 else [])
    # The other nodes can commit 44 before or after trust if peers have quorum.
    return [(3,)] if mode < 40 else [(3, 4), (4, 3)]


# At 43, try each saved vote with an immediate or delayed landing record.
SCHEDULES = {
    (mode, 1, *delay, *tail)
    for mode in (11, 12, 21, 22, 31, 32, 41, 42, 51, 52)
    for delay in [(), (2,)]
    for tail in endings(mode)
}
# Insert one successful trust refresh at every allowed boundary.
# An older copy must lose its marker even if trust follows block sync.
RESTORE = {
    (mode, 1, *steps[:pos], 3, *steps[pos:])
    for mode, steps in [(61, (9, 8, 10)), (71, (9, 10, 8, 4)), (81, (9, 10, 8, 4))]
    for pos in range(len(steps) + 1)
}
# With 44 already durable and trust established before launch, the launcher
# has no waiting poll. Comet still has to finish its own handshake.
CRASH = {
    (mode, 1, *steps[:pos], 3, *steps[pos:])
    for mode in (91, 101, 111)
    for pos in range(4)
    for steps in [(9, 11) if (mode, pos) == (101, 0) else (9, 11, 10)]
}
# A direct launch or a switch from observer can stop just after the
# marker write. The observer can also stop before exec instead.
OWNER = {
    (mode, 1, *start, *cut, 14)
    for mode in (121, 151, 161)
    for start in [(3, 9), (9, 3, 12, 18)]
    for cut in [(), (15, 9)]
} | {(mode, 1, 9, 3, 12, 15, 9, 14) for mode in (121, 151, 161)} | {
    (131, 1, 3, 9, 15, 9), (141, 1, 3, 9, 15, 9),
    (171, 1, 3, 9, 17, 9, 14), (171, 1, 9, 3, 12, 18, 17, 9, 14),
}
# Same stopped prefix, with one L1 change on either side of the new
# process's eligibility check. Only the action schedules go to Rust.
ADMISSION = {
    (181, 1, 9, 3, 12, 19, 18, 20, 12, 18, 14),
    (191, 1, 9, 3, 12, 21, 18, 14),
    (201, 1, 9, 3, 12, 18, 19, 14),
    (211, 1, 9, 3, 12, 22),
    (221, 1, 9, 3, 12, 18, 22),
    (231, 1, 9, 3, 12, 19, 20, 18, 14),
    (241, 1, 9, 3, 12, 23, 18, 14, 25, 20),
    (251, 1, 9, 3, 12, 24, 18, 14, 26),
}
# The fixture validator has a saved precommit at 44. Step 27 lets
# stock consensus attempt its first round-zero prevote at 45.
FIRST_VOTE = {
    (262, 1, 9, 3, 12, 21, 18, 14, 27),
    (272, 1, 9, 3, 12, 19, 18, 20, 12, 18, 14, 27),
    (282, 1, 9, 3, 12, 18, 19, 14, 27),
    (292, 1, 9, 3, 12, 23, 18, 14, 25, 27),
    (302, 1, 9, 3, 12, 18, 19, 14, 20, 27),
    (312, 1, 9, 3, 12, 18, 14, 27),
    (322, 1, 9, 3, 12, 24, 18, 14, 26),
    (332, 1, 9, 3, 12, 23, 18, 14, 27),
    (342, 1, 9, 3, 12, 24, 18, 14, 27),
}
# The final worker tick is released before signing, after a prevote or
# during precommit wait. Mode 382 keeps generation zero throughout.
GENERATION_EXIT = {
    (352, 1, 9, 3, 12, 24, 18, 14, 29, 30),
    (362, 1, 9, 3, 12, 24, 18, 14, 27, 29, 30),
    (372, 1, 9, 3, 12, 24, 18, 14, 27, 28, 29, 30),
    (382, 1, 9, 3, 12, 18, 14, 27, 28),
}
# A matching EL word and a mismatching Comet hash. The paused consensus
# loop stops at one of five boundaries before the worker reads slot 257.
CHECKPOINT_EXIT = {
    (692 + 10 * i, 1, 9, 3, 12, 23, 18, 14, *(31, 32, 27, 34)[:i], 29, 30, 43)
    for i in range(5)
}
SHUTDOWN_RACE = {
    (742, 1, 9, 3, 12, 23, 18, 14, 31, 32, 29, 44, 30, 43),
    (752, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 29, 45, 30, 43),
    (762, 1, 9, 3, 12, 23, 18, 14, 31, 32, 29, 44, 45, 30, 43),
}
# Step 31 observes the signed proposal. Step 32 stops before the prevote.
# Step 33 finalizes recovery at the existing checkpoint after preparation.
PROPOSAL_REFRESH = {
    (392, 1, 9, 3, 12, 24, 18, 14, 31, 29, 30),
    (402, 1, 9, 3, 12, 24, 18, 14, 31, 32, 29, 30),
    (412, 1, 9, 3, 12, 23, 18, 14, 31, 33, 29, 30),
    (422, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 29, 30),
    (432, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 29, 30),
    (442, 1, 9, 3, 12, 23, 18, 14, 31, 32, 33, 27, 29, 30),
    (452, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27),
    (462, 1, 9, 3, 12, 24, 18, 14, 31, 32, 27, 29, 30),
}
# Hold the worker through a block precommit, decision, FinalizeBlock or Commit.
COMMIT_REFRESH = {
    (472, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 34, 29, 30),
    (482, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 34, 35, 29, 30),
    (492, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 34, 35, 36, 29, 30),
    (502, 1, 9, 3, 12, 23, 18, 14, 31, 33, 32, 27, 34, 35, 36, 37, 29, 30),
    (512, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 33, 37, 29, 30),
    (522, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37, 33, 29, 30),
    (532, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36, 37),
    (542, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 33, 34, 35, 36, 37, 29, 30),
    (552, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 33, 35, 36, 37, 29, 30),
    (562, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 33, 36, 37, 29, 30),
}
# Crash after FinalizeBlock or Commit. Release the first refresh of the
# fresh app before, during or after the stock replay handshake.
COMMIT_REPLAY = {
    (572 + cut * 60 + index * 10, 1, 9, 3, 12, 23, 18, 14, 31, 32, 27, 34, 35, 36,
     *commit, *suffix)
    for cut, commit in enumerate([(), (37,)])
    for index, suffix in enumerate([
        (33, 38, 29),
        (33, 38, 39, 29, 30),
        (33, 38, 39, 40, 29, 30),
        (33, 38, 39, 40, 41, 29, 30),
        (38, 42, 39, 40, 41),
        (38, 39, 40, 41, 42),
    ])
}
WAL = {(1, 1, 2, 3, 4, 5, 6, 7), (2, 1, 4, 5, 6, 7)}
INDEPENDENT = {
    (11, 1, 3, 6, 5), (12, 1, 2, 3, 7, 5),
    (21, 1, 2, 3, 5), (22, 1, 3, 6, 5),
    (31, 1, 3), (32, 1, 2, 3),
    (41, 1, 2, 3, 4), (42, 1, 2, 4, 3),
    (51, 1, 3, 4), (52, 1, 4, 3),
    (61, 1, 3, 9, 8, 10), (61, 1, 9, 8, 10, 3),
    (71, 1, 3, 9, 10, 8, 4), (71, 1, 9, 10, 8, 4, 3),
    (81, 1, 3, 9, 10, 8, 4), (81, 1, 9, 10, 3, 8, 4),
    (81, 1, 9, 10, 8, 3, 4), (81, 1, 9, 10, 8, 4, 3),
    (91, 1, 3, 9, 11, 10), (91, 1, 9, 11, 10, 3),
    (101, 1, 3, 9, 11), (101, 1, 9, 11, 10, 3),
    (111, 1, 3, 9, 11, 10), (111, 1, 9, 11, 10, 3),
    (121, 1, 9, 3, 12, 18, 14),
    (131, 1, 3, 9, 15, 9), (141, 1, 3, 9, 15, 9),
    (151, 1, 9, 3, 12, 15, 9, 14), (151, 1, 9, 3, 12, 18, 15, 9, 14),
    (161, 1, 3, 9, 15, 9, 14),
    (171, 1, 3, 9, 17, 9, 14), (171, 1, 9, 3, 12, 18, 17, 9, 14),
} | ADMISSION | FIRST_VOTE | GENERATION_EXIT | PROPOSAL_REFRESH | COMMIT_REFRESH | COMMIT_REPLAY | CHECKPOINT_EXIT | SHUTDOWN_RACE


def typed(rows, row_type):
    if not rows or any(type(x) is not int or x < 0 for row in rows for x in row):
        raise SystemExit(f"Invalid observation {rows}")
    return tuple(row_type(*row) for row in rows)


def build_launcher(client, *, extra=()):
    launcher = client / "tools/etna-comet"
    for name in ("restart_test.go", "stock_handshake_test.go",
                 "owner_test.go", "owner_process_test.go", *extra):
        shutil.copyfile(HERE / "testdata" / name, launcher / name)
    run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false",
         "-o", str(client / "crates/abci/etna-restart.test"), "."],
        launcher, timeout=300, env={**os.environ, "GOWORK": "off", "GOPROXY": "off"})


def observe(client, schedules=None):
    """The signer scenarios consume saved statuses. Restore uses a live app."""
    signer = None if schedules is None else schedules & SCHEDULES
    live_cases = (RESTORE | CRASH | OWNER | ADMISSION | FIRST_VOTE |
                  GENERATION_EXIT | PROPOSAL_REFRESH | COMMIT_REFRESH | COMMIT_REPLAY |
                  CHECKPOINT_EXIT | SHUTDOWN_RACE)
    restore = None if schedules is None else schedules & live_cases
    path = client / "statuses.json"
    path.write_text(json.dumps(replay(client, "restart::replay", signer)))
    output = run(
        ["./etna-restart.test", "-test.v",
         "-test.run=^TestEtna(Restart|MalformedStatusPreservesOwner)$", "-test.timeout=90s"],
        client / "crates/abci", env={**os.environ, "ETNA_RESTART_INPUT": str(path)},
    )
    if "--- PASS: TestEtnaMalformedStatusPreservesOwner " not in output:
        raise SystemExit("Missing post-handshake status error check")
    traces = [typed(json.loads(line.removeprefix("ETNA ")), Row)
              for line in output.splitlines() if line.startswith("ETNA ")]
    live = replay(client, "restart::handshake::replay", restore, ignored=True)
    for rows in live:
        mode = rows[0][0] if rows else 0
        row_type = OwnerRow if mode >= 120 else CrashRow if mode >= 90 else RestoreRow
        traces.append(typed(rows, row_type))
    return index(traces, INDEPENDENT if schedules is None else schedules)


def controls(logs):
    saved = logs[12, 1, 2, 3, 7, 5]
    rebuilt = logs[41, 1, 2, 3, 4]
    return [
        saved[:-1],
        changed(saved, 0, phase=2, target=40, gate=1),  # Reused prior trust.
        changed(saved, 1, gate=1),  # Signed without the landing record.
        changed(saved, 3, reply=1),  # Replayed a prevote after a precommit.
        changed(saved, 3, disk=1),  # Regressed the step on refusal.
        changed(saved, reply=2),  # Refused a matching retry.
        changed(logs[11, 1, 3, 6, 5], 2, reply=1),  # Returned a nil vote.
        changed(logs[21, 1, 2, 3, 5], 2, target=40),  # Matched the old checkpoint.
        changed(logs[31, 1, 3], gate=1),  # Rebuilt home, no local commit.
        changed(rebuilt, 2, gate=1),  # Trust alone unlocked the key.
        changed(rebuilt, gate=2),  # Stayed fenced after catch-up.
        changed(logs[42, 1, 2, 4, 3], 2, gate=1),  # Head alone unlocked the key.
        changed(logs[51, 1, 3, 4], gate=1),  # Lost signing state.
    ]


def restore_controls(logs):
    intact = logs[61, 1, 3, 9, 8, 10]
    clean = logs[71, 1, 3, 9, 10, 8, 4]
    stale = logs[81, 1, 3, 9, 10, 8, 4]
    delayed = logs[81, 1, 9, 10, 8, 3, 4]
    return [
        intact[:-1],
        changed(intact, 2, gate=1),  # Resumed at 42.
        changed(intact, 2, owner=0),  # Cleared before handshake.
        changed(intact, 3, handshake=42),  # Info missed the replayed commit.
        # Skipping a zero-block handshake leaves every other column unchanged.
        tuple(row._replace(handshake=0) for row in clean),
        changed(clean, 4, handshake=43),  # Counted peer catch-up as replay.
        changed(intact, gate=2),  # Missed the original store's replay.
        changed(clean, 4, gate=1),  # Resumed without the original owner.
        changed(clean, disk=0),  # Lost signing history.
        changed(stale, 3, owner=1),  # Handshake left an old marker despite trust.
        changed(stale, 4, gate=1),  # Catch-up revived the cleared marker.
        changed(delayed, 2, owner=1),  # Cleanup waited for trust.
        changed(delayed, 3, owner=1),  # Block sync restored the old marker.
        changed(delayed, 4, gate=1),  # Trust at H-1 admitted a rebuilt home.
        changed(logs[81, 1, 9, 10, 8, 4, 3], 4, gate=1),  # H without trust.
        changed(logs[71, 1, 9, 10, 8, 4, 3], 4, gate=1),  # Head alone sufficed.
    ]


def crash_controls(logs):
    before = logs[91, 1, 3, 9, 11, 10]
    after = logs[101, 1, 3, 9, 11]
    older = logs[111, 1, 3, 9, 11, 10]
    delayed = logs[101, 1, 9, 11, 10, 3]
    return [
        after[:-1],  # Initial eligibility did not finish Comet recovery.
        changed(before, 0, head=44),  # Pending state survived a restart.
        changed(before, 2, gate=1),  # Trust alone with a rebuilt home.
        changed(before, 3, finalized=0, commits=0),  # Used cached results too early.
        changed(before, 3, commits=0),  # Finalized without committing.
        changed(before, comet=43),  # Lost the Comet state update.
        changed(after, 2, gate=2),  # Waited despite a durable app and fresh trust.
        changed(after, finalized=1, commits=1),  # Applied the durable block twice.
        changed(after, handshake=0),  # Skipped a necessary state-only replay.
        changed(older, 0, head=43),  # Ignored EL alignment.
        changed(older, 3, finalized=1, commits=1),  # Missed the older prefix.
        changed(delayed, 3, gate=1),  # Handshake alone restored trust.
    ]


def owner_controls(logs):
    same = logs[121, 1, 9, 3, 12, 18, 14]
    missing = logs[131, 1, 3, 9, 15, 9]
    other = logs[141, 1, 3, 9, 15, 9]
    before = logs[151, 1, 9, 3, 12, 15, 9, 14]
    after = logs[151, 1, 9, 3, 12, 18, 15, 9, 14]
    replaced = logs[161, 1, 3, 9, 15, 9, 14]
    failed = logs[171, 1, 9, 3, 12, 18, 17, 9, 14]
    return [
        same[:-1],  # A successful write alone cannot finish startup.
        changed(same, 1, event=4),  # Used the key before trust.
        changed(same, 1, query=2),  # Missing the post-handshake status check.
        changed(same, 3, query=0),  # No fresh poll after trust changed.
        changed(other, 2, event=1),  # Wrong reason for waiting at 43.
        changed(missing, 2, event=2),  # Premature restart while fenced.
        changed(same, 4, query=0),  # Reused the positive poll across exec.
        changed(missing, event=4),  # Restarted with a key at 43 after losing the marker.
        changed(other, 2, owner=1),  # Overwrote another owner while fenced.
        changed(before, 3, owner=1),  # The poll published the marker.
        changed(before, 4, disk=0),  # The crash lost the saved vote.
        changed(after, 4, info=1),  # Handshake before the write barrier.
        changed(after, 5, owner=0),  # The marker disappeared on process exit.
        changed(after, 6, query=0),  # Skipped the fresh launch check.
        changed(after, info=0),  # FilePV without a handshake.
        changed(replaced, 2, owner=2),  # Left the previous address in place.
        changed(failed, 4, event=3),  # A failed rename was treated as success.
        changed(failed, 4, info=1),  # Entered Comet despite the failed write.
        changed(failed, event=1),  # No FilePV after repair and retry.
    ]


def admission_controls(logs):
    cases = {key[0]: trace for key, trace in logs.items()}
    waiting = cases[181]
    pending = cases[201]
    return [
        changed(waiting, 4, phase=2),  # Trusted without the new record.
        changed(waiting, 4, target=40),  # Kept the old target after the poll.
        changed(waiting, 5, query=0),  # Used the result from before exec.
        changed(waiting, 5, owner=1, event=3, query=1, info=0),
        waiting[:5] + waiting[8:],  # Bypassed the second observer.
        changed(waiting, 6, phase=1),  # Retry did not restore trust.
        changed(waiting, 8, query=0),  # Second exec skipped the gate.
        changed(cases[191], 4, target=40),  # Lost the newer match.
        changed(pending, 4, owner=0),  # No marker before the new read.
        changed(pending, phase=2),  # FilePV did not restore app trust.
        changed(pending, event=1, query=2),  # Returned to observer after writing.
        pending[:-1],
        changed(cases[211], owner=1),  # Wrote the marker after disconnection.
        changed(cases[211], phase=2, event=2),  # Ignored recovery at the same height.
        changed(cases[221], owner=0),  # Rolled back the previous marker write.
        changed(cases[221], event=4, info=1),  # Started after losing ABCI.
        changed(cases[221], disk=0),  # Lost the saved vote on halt.
        changed(cases[231], 6, event=1),  # Missed the retry completed before exec.
        changed(cases[241], 5, target=42),  # Treated /status as a new L1 read.
        changed(cases[241], 7, phase=2, target=40),  # Missed the delayed target.
        changed(cases[251], 4, phase=3, event=7),  # Halted before learning recovery.
        cases[251][:-1],  # Omitted the delayed generation check.
    ]


def first_vote_controls(logs):
    cases = {key[0]: trace for key, trace in logs.items()}
    pending, halted = cases[282], cases[322]
    return [
        changed(cases[262], 0, disk=1),  # Wrong prior signing step.
        changed(cases[262], event=9),  # Nil despite an accepted proposal.
        changed(cases[272], 5, owner=1, event=3),  # Key before the retry.
        pending[:-1],  # Startup alone cannot establish a vote.
        pending[:-2] + pending[-1:],  # Vote without startup.
        changed(pending, -2, disk=3),  # Signed before releasing the loop.
        changed(pending, disk=2),  # No new persisted prevote.
        changed(pending, phase=2),  # A vote does not complete slot 257.
        changed(pending, event=9),
        changed(pending, head=45),  # A prevote is insufficient to advance the app.
        changed(cases[292], -2, target=40),
        changed(cases[292], event=9),
        changed(cases[302], phase=1),  # Retry completed before voting.
        changed(cases[312], event=8),  # Block beyond the unsettled limit.
        changed(cases[312], event=10),  # Nil for the wrong reason.
        changed(halted, disk=3),
        halted + (pending[-1]._replace(mode=322),),
        changed(cases[332], target=42),  # Proposal assembly refreshed trust.
        changed(cases[332], event=9),
        changed(cases[342], event=8),  # Old domain advanced despite supersession.
        changed(cases[342], event=9),  # Backpressure masked the generation change.
        changed(cases[342], phase=3, event=7, disk=2),
    ]


def generation_exit_controls(logs):
    cases = {key[0]: trace for key, trace in logs.items()}
    early, vote, commit, pressure = (cases[mode] for mode in (352, 362, 372, 382))
    return [
        early[:-1],  # ABCI EOF without confirmation of launcher exit.
        early[:-2] + early[-1:],  # Missing worker stop.
        changed(early, -2, disk=3),  # New signature before disconnect.
        changed(early, phase=2),  # Reported ready after exit.
        changed(vote, -3, event=9),  # Wrong placeholder reason.
        changed(vote, -2, event=7),  # Collapsed worker and launcher events.
        changed(vote, disk=2),  # Reverted to the previous height.
        changed(vote, disk=4),  # Signed again after EOF.
        vote[:-1] + (commit[-3]._replace(mode=362),) + vote[-1:],
        commit[:-3] + commit[-2:],  # Unobserved precommit.
        changed(commit, -3, disk=3),  # Precommit missing on disk.
        changed(commit, -3, head=45),  # Nil advanced the chain.
        changed(commit, -2, query=1),  # Queried the dead app.
        changed(commit, owner=0),  # Lost the owner marker on exit.
        changed(commit, disk=3),
        changed(pressure, -2, event=10),  # A height limit is not a generation change.
        pressure + tuple(row._replace(mode=382) for row in commit[-2:]),
    ]


def checkpoint_exit_controls(logs):
    cases = {key[0]: trace for key, trace in logs.items()}
    early, signed, judged, vote, commit = (cases[mode] for mode in (692, 702, 712, 722, 732))
    return [
        early[:-3] + early[-2:],  # No worker stop.
        early[:-2] + early[-1:],  # Tried to restart before reaping the launcher.
        early[:-1],
        changed(early, -3, disk=5),
        changed(signed, -4, event=13),
        changed(signed, -2, disk=2),
        changed(judged, -4, event=15),  # Proposal confused with record comparison.
        changed(judged, -3, disk=3),
        changed(judged, -3, phase=2),
        changed(vote, -4, event=9),
        changed(vote, -2, disk=6),
        vote[:-2] + (commit[-4]._replace(mode=722),) + vote[-2:],
        changed(commit, -3, disk=4),
        changed(commit, -2, owner=0),
        changed(commit, head=45),
        changed(commit, phase=0, event=21),  # Open succeeded despite the evidence.
        changed(commit, info=1),
        changed(commit, disk=2),
    ]


def shutdown_controls(logs):
    cases = {key[0]: trace for key, trace in logs.items()}
    vote, commit, both = (cases[mode] for mode in (742, 752, 762))
    return [
        changed(vote, -4, disk=3),  # Prevote already on disk at EOF.
        changed(vote, -3, phase=2),
        changed(vote, -3, disk=5),
        changed(vote, -3, event=9),
        changed(vote, -2, disk=6),  # Unobserved precommit at termination.
        changed(commit, -4, disk=5),
        changed(commit, -3, disk=4),
        changed(commit, -3, query=1),
        changed(commit, -2, owner=0),
        changed(both, -4, target=42),
        both[:-4] + both[-3:],  # No prevote before precommit.
        both[:-3] + (both[-2], both[-3], both[-1]),  # Signature after launcher exit.
        changed(both, head=45),
        changed(both, event=21, phase=0),
        both[:-1],
    ]


def proposal_refresh_controls(logs):
    cases = {key[0]: trace for key, trace in logs.items()}
    placeholder, rejected, signed, accepted = (cases[m] for m in (392, 402, 412, 422))
    before, after, stable, nil = (cases[m] for m in (432, 442, 452, 462))
    return [
        changed(placeholder, -3, disk=2),  # No proposal on disk.
        changed(placeholder, -3, event=14),  # Prepared an envelope on supersession.
        changed(placeholder, disk=3),  # Prevote after disconnect.
        changed(rejected, -3, event=16),  # Accepted the empty placeholder.
        changed(rejected, -3, disk=3),  # Voted during ProcessProposal.
        changed(signed, -4, event=13),  # Retroactively replaced the proposal.
        changed(signed, -3, target=42),  # A publication updated the cached target.
        changed(signed, -2, owner=0),
        changed(accepted, -3, event=15),  # Rejected the still-canonical anchor.
        changed(accepted, disk=2),  # Rolled back FilePV on exit.
        before[:-5] + before[-4:],  # No recovery before the halt.
        before[:-4] + before[-3:],  # Voted without a verdict.
        changed(before, -3, event=10),  # Substituted a nil prevote.
        changed(before, -3, head=45),  # Confused a vote with a commit.
        changed(after, -4, disk=3),  # Voted before recovery.
        changed(after, -3, phase=3),  # Halted before signing.
        changed(stable, event=10),
        changed(nil, -3, event=8),  # Voted for a rejected proposal.
    ]


def commit_refresh_controls(logs):
    cases = {key[0]: trace for key, trace in logs.items()}
    signed, decided, pending, durable = (cases[m] for m in (472, 482, 492, 502))
    stable = cases[532]
    return [
        changed(signed, -3, event=11),  # Replaced the block precommit with nil.
        changed(signed, -3, disk=3),  # Prevote still on disk.
        changed(signed, disk=4),  # Lost the signed block on exit.
        changed(decided, -3, head=45),  # A decision advanced the app.
        pending[:-4] + pending[-3:],  # Finalized without a decision.
        changed(pending, -3, head=45),  # Published the pending height.
        changed(pending, -2, head=45),  # Exit persisted the pending state.
        durable[:-4] + durable[-3:],  # Committed without finalizing.
        changed(durable, -3, head=44),  # Commit never advanced the app.
        changed(durable, owner=0),
        changed(durable, -2, phase=1),  # Worker missed the generation change.
        changed(cases[512], -4, target=42),  # L1 changed the cached target.
        changed(cases[522], -3, disk=3),  # Recovery rolled back the precommit.
        stable[:-2] + stable[-1:] + stable[-2:-1],  # Reordered app calls.
        changed(stable, event=19),
    ]


def commit_replay_controls(logs):
    cases = {key[0]: trace for key, trace in logs.items()}
    cold, saved = cases[602], cases[662]
    return [
        changed(cases[572], -2, phase=2, target=40),  # Reused the first process's trust.
        changed(cases[572], -2, head=45),  # Recovered the EL head as a durable app height.
        changed(cases[572], -2, disk=3),
        changed(cases[582], -3, event=24),  # Installed FilePV before trust.
        changed(cases[592], -3, head=45),  # Cold FinalizeBlock persisted early.
        changed(cases[592], -2, head=45),  # A fatal poll committed a pending block.
        changed(cold, -5, event=23),  # Used the saved response while ABCI was behind.
        changed(cold, -4, event=27),
        changed(cold, -3, head=44),
        changed(cold, -3, phase=2, target=42),  # Handshake granted trust by itself.
        cold[:-4] + cold[-3:],  # Missing replay response.
        changed(cases[612], -3, event=22),  # Ignored a match and the original owner at H-1.
        changed(cases[622], -2, query=1),  # Missing the cleanup query after replay.
        changed(cases[632], -2, head=44),  # Rolled back a committed block.
        changed(cases[642], -3, info=0),
        changed(cases[652], -3, event=26),  # Called the real app again.
        changed(saved, -5, event=22),
        changed(saved, owner=0),
        changed(cases[672], event=28),
        changed(cases[682], -2, event=29),  # Used a future match for admission.
    ]


def wal_controls(logs):
    by_mode = {key[0]: trace for key, trace in logs.items()}
    kept, missing = by_mode[1], by_mode[2]
    return [
        kept[:-1],
        kept[:1] + kept[2:],  # Omitted the earlier-step request.
        kept[:2] + kept[3:],  # Returned a vote without retrying it.
        kept[:1] + kept[2:3] + kept[1:2] + kept[3:],
        missing[:1] + tuple(row._replace(mode=2) for row in kept[1:3]) + missing[1:],
        changed(kept, 1, lock=1),
        changed(kept, 1, request=2),
        changed(kept, 1, reply=1),
        changed(kept, 2, lock=0),
        changed(kept, 2, request=1),
        changed(kept, 2, reply=2),
        changed(kept, 2, queued=1),  # Before the consensus caller returns.
        changed(kept, 3, queued=0),
        changed(missing, 1, queued=1),
        changed(kept, 3, lock=0),
        changed(missing, 1, lock=1),
        changed(kept, 4, vote=2),
        changed(missing, 2, vote=1),
        changed(kept, 5, lock=1),  # Ignored the new quorum.
        changed(missing, 3, precommit=2),  # Already signed at the unlock event.
        changed(kept, precommit=1),
        changed(missing, lock=0),
    ]


def compare(jar, scenario, module, row_type, model, actual, logs, negative, traces, *,
            setup_rows=0, peer="client", control_batch=None, control_key=None):
    for key, trace in model.items():
        if actual[key] != trace:
            raise SystemExit(f"Schedule {key}\nTLC {trace}\n{peer} {actual[key]}")
    named = {"AncestorTrace", "BallotTrace", "CrashTrace", "OwnerTrace", "StartTrace", "SyncTrace", "WriteTrace"}
    label = f"{scenario} ({module})" if module in named else scenario
    observations = sum(len(trace) - setup_rows for trace in model.values())
    print(f"{label} TLC -> {peer}: {len(model)} histories, {observations} observations")
    if traces:
        print(label, *row_type._fields)
        for trace in logs.values():
            for row in trace:
                print(" ", *row)
    rejected = check_recorded(jar, scenario, module, row_type, logs, negative,
                              control_batch=control_batch, control_key=control_key)
    print(f"{label} {peer} -> TLC: {len(logs)} independent histories, "
          f"{rejected} negative controls rejected")


def check_recorded(jar, scenario, module, row_type, logs, negative, *,
                   control_batch=None, control_key=None):
    """Require the reverse projection to accept exactly the observed histories."""
    independent = set(logs.values())
    bad = list(negative(logs))
    if len(set(bad)) != len(bad) or independent.intersection(bad):
        raise SystemExit(f"Redundant {scenario} negative controls")
    # Large literal histories can exhaust the parser's heap. Repeat all
    # positives unless each control identifies its original input. In that
    # case keep those positives in the same batch and require full coverage.
    size = max(1, len(bad)) if control_batch is None else control_batch
    if size <= 0:
        raise ValueError("control_batch must be positive")
    unchecked = independent.copy()
    for offset in range(0, max(1, len(bad)), size):
        controls = bad[offset:offset + size]
        expected = independent
        if control_key is not None and controls:
            expected = {logs[control_key(trace)] for trace in controls}
        batch = [*expected, *controls]
        matched = tlc(jar, scenario, batch, module=module, row_type=row_type)
        if matched != expected:
            raise SystemExit(f"Missing {expected - matched}, unexpected {matched - expected}")
        unchecked.difference_update(matched)
    if unchecked:
        raise SystemExit(f"Unchecked {scenario} histories: {len(unchecked)}")
    return len(bad)


def stock_consensus(launcher, *options):
    # --revision may select a different client. Do not attribute a stock
    # replay to a launcher that actually links another engine.
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off"}
    engine = json.loads(run(["go", "list", "-mod=readonly", "-m", "-json",
                             "github.com/cometbft/cometbft"], launcher, env=env))
    stock = json.loads(run([sys.executable, "-B", "check.py", *options],
                           HERE.parent / "comet", timeout=450, env=env))
    module = f"{engine['Path']}@{engine['Version']}"
    if "Replace" in engine or module != stock["module"] or engine.get("Sum") != stock["sum"]:
        raise SystemExit(f"Launcher dependency {module} differs from stock {stock['module']}")
    return stock


def stock_histories(launcher):
    stock = stock_consensus(launcher, "--wal-only")
    return index([typed(rows, WalRow) for rows in stock["histories"]], WAL)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of both clients")
    parser.add_argument("--traces", action="store_true", help="print independent replay results")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna Rust and Go at {revision}", flush=True)
    jar = args.jar.resolve(strict=True)
    restart = index(tlc(jar, "SignerRestart", module="RestartTrace", row_type=Row), SCHEDULES)
    restore = index(tlc(jar, "StoreRestore", module="RestoreTrace", row_type=RestoreRow), RESTORE)
    crash = index(tlc(jar, "StoreRestore", module="CrashTrace", row_type=CrashRow), CRASH)
    owner = index(tlc(jar, "StoreRestore", module="OwnerTrace", row_type=OwnerRow), OWNER)
    admission = index(tlc(jar, "Admission", module="AdmissionTrace", row_type=OwnerRow), ADMISSION)
    vote = index(tlc(jar, "FirstVote", module="AdmissionTrace", row_type=OwnerRow), FIRST_VOTE)
    exits = index(tlc(jar, "GenerationExit", module="AdmissionTrace", row_type=OwnerRow),
                  GENERATION_EXIT)
    checkpoint = index(tlc(jar, "CheckpointExit", module="AdmissionTrace", row_type=OwnerRow),
                       CHECKPOINT_EXIT)
    closing = index(tlc(jar, "ShutdownRace", module="AdmissionTrace", row_type=OwnerRow),
                    SHUTDOWN_RACE)
    proposals = index(tlc(jar, "ProposalRefresh", module="AdmissionTrace", row_type=OwnerRow),
                      PROPOSAL_REFRESH)
    commits = index(tlc(jar, "CommitRefresh", module="AdmissionTrace", row_type=OwnerRow),
                    COMMIT_REFRESH)
    replays = index(tlc(jar, "CommitReplay", module="AdmissionTrace", row_type=OwnerRow),
                    COMMIT_REPLAY)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        build_launcher(client)
        logs = observe(client)
        actual = observe(client, restart.keys() | restore.keys() | crash.keys() |
                         owner.keys() | admission.keys() | vote.keys() | exits.keys() |
                         proposals.keys() | commits.keys() | replays.keys() | checkpoint.keys() |
                         closing.keys())
        stock = stock_histories(client / "tools/etna-comet")
    for scenario, module, row_type, model, negative in [
        ("SignerRestart", "RestartTrace", Row, restart, controls),
        ("StoreRestore", "RestoreTrace", RestoreRow, restore, restore_controls),
        ("StoreRestore", "CrashTrace", CrashRow, crash, crash_controls),
        ("StoreRestore", "OwnerTrace", OwnerRow, owner, owner_controls),
        ("Admission", "AdmissionTrace", OwnerRow, admission, admission_controls),
        ("FirstVote", "AdmissionTrace", OwnerRow, vote, first_vote_controls),
        ("GenerationExit", "AdmissionTrace", OwnerRow, exits, generation_exit_controls),
        ("CheckpointExit", "AdmissionTrace", OwnerRow, checkpoint, checkpoint_exit_controls),
        ("ShutdownRace", "AdmissionTrace", OwnerRow, closing, shutdown_controls),
        ("ProposalRefresh", "AdmissionTrace", OwnerRow, proposals, proposal_refresh_controls),
        ("CommitRefresh", "AdmissionTrace", OwnerRow, commits, commit_refresh_controls),
        ("CommitReplay", "AdmissionTrace", OwnerRow, replays, commit_replay_controls),
    ]:
        cases = {key: trace for key, trace in logs.items() if key in model}
        compare(jar, scenario, module, row_type, model, actual, cases, negative, args.traces)

    # The stock fixture independently supplies both marker inputs. Each
    # observation serves for the forward comparison and the reverse search.
    wal = index(tlc(jar, "WalReplay", module="WalTrace", row_type=WalRow), WAL)
    compare(jar, "WalReplay", "WalTrace", WalRow, wal, stock, stock, wal_controls, args.traces)


if __name__ == "__main__":
    main()
