"""Compare Etna startup decisions and checkpoint replay with the shared transitions."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import index, replay, stage
from restart import build_launcher, compare, typed

StartRow = namedtuple("StartRow", "mode step el latest result base root")
SyncRow = namedtuple("SyncRow", "mode step head root offline phase target pin installed")
AncestorRow = namedtuple("AncestorRow", "mode step head floor root phase target record pin published")
# Pin the inputs separately from both sets of observed results.
STARTS = {(mode, 1, 2, 3) if mode == 17 else
          (mode, 1, 2) if mode in (11, 15, 16, 23, 24) else (mode, 1)
          for mode in range(11, 25)}
REPLAYS = {
    (1, 1, 2, 3, 4), (2, 1, 2, 5, 2, 3, 4),
    (3, 1, 2, 5, 3, 4), (4, 1, 2, 3, 5, 4),
    (5, 1, 6, 5, 2, 3, 4),
}
TIP_REPLAYS = {(6, 1, 2, 3, 4, 5, 8), (7, 1, 2, 3, 4, 5, 7, 8)}
ANCESTORS = {
    (8, 1, 3, 2, 3, 2, 3, 2, 3, 2, 3),
    (9, 1, 2, 2, 4, 2, 3, 2, 3),
    (10, 1, 2, 2, 2, 2, 4, 3),
}
REFRESH = {
    (11, 1, 2, 2, 3, 5, 4, 2, 3, 2, 3),
    (12, 1, 2, 2, 3, 2, 2, 5, 4, 3),
    (13, 1, 2, 2, 3, 5, 2, 2, 3),
    (14, 1, 2, 2, 3, 5, 3, 2, 2, 3),
}
RETRIES = {
    (15, 1, 2, 2, 3, 5, 6, 7, 8, 3, 2, 2, 3),
    (16, 1, 2, 2, 3, 5, 4, 6, 3, 2, 2, 3),
    (17, 1, 6, 3, 2, 2, 3, 5, 3, 2, 2, 3),
    (18, 1, 2, 2, 3, 5, 6, 2, 2, 7, 8, 3),
    (19, 1, 2, 2, 3, 6, 5, 7, 8, 4, 2, 2, 3),
}
SAME_HEIGHT = {
    (20, 1, 3, 2, 5, 3, 2, 2, 2, 3),
    (21, 1, 2, 2, 2, 2, 3, 5, 3),
    (22, 1, 2, 2, 4, 5, 3, 2, 2, 3),
    (23, 1, 2, 2, 2, 2, 4, 5, 4, 3),
    (24, 1, 2, 2, 2, 2, 3, 6, 5, 7, 8, 3),
    (25, 1, 2, 5, 2, 2, 2, 3),
}
LAG = {
    (26, 1, 2, 2, 9, 3, 2, 2, 3),
    (27, 1, 9, 2, 2, 9, 2, 2, 3),
    (28, 1, 2, 2, 3, 9, 3, 2, 2, 3),
    (29, 1, 2, 2, 2, 2, 4, 9, 3),
    (30, 1, 2, 2, 2, 2, 3, 9, 7, 8, 3),
    (31, 1, 2, 2, 2, 2, 9, 9, 3),
    (32, 1, 2, 2, 9, 4, 9, 3, 2, 2, 3),
    (33, 1, 2, 2, 2, 2, 3, 9, 7, 8, 9, 7, 8, 3),
    (34, 1, 10, 3, 2, 2, 2, 2, 3),
    (35, 1, 2, 2, 10, 9, 3, 2, 2, 3),
}
RESUMES = {
    (36, 1, 3, 11, 3, 2, 2, 3, 2, 2, 3),
    (37, 1, 2, 4, 11, 2, 3, 2, 2, 3),
    (38, 1, 2, 2, 3, 11, 3, 5, 2, 2, 3),
    (39, 1, 2, 2, 3, 2, 5, 11, 3, 2, 3),
    (40, 1, 2, 2, 2, 2, 3, 11, 3),
    (41, 1, 2, 2, 3, 6, 5, 11, 3, 2, 2, 3),
    (42, 1, 2, 2, 2, 2, 3, 5, 3, 11, 4, 3),
    (43, 1, 3, 2, 5, 11, 3, 2, 2, 2, 3),
    (44, 1, 2, 2, 2, 2, 4, 11, 3),
    (45, 1, 3, 2, 2, 3, 6, 5, 11, 3, 2, 2, 3),
    (46, 1, 3, 2, 2, 3, 2, 5, 11, 3, 2, 3),
    (47, 1, 3, 2, 2, 2, 2, 3, 11, 3),
    (48, 1, 3, 11, 3, 2, 11, 3, 2, 3, 2, 2, 3),
    (49, 1, 3, 11, 3, 11, 3, 2, 2, 3, 2, 2, 3),
    (50, 1, 3, 2, 2, 3, 11, 3, 6, 5, 11, 3, 2, 2, 3),
    (51, 1, 3, 2, 2, 3, 11, 3, 2, 5, 11, 3, 2, 3),
    (52, 1, 2, 2, 2, 2, 3, 11, 4, 11, 3),
    (53, 1, 2, 2, 2, 2, 3, 11, 11, 3),
}
IN_FLIGHT = {
    (54, 1, 12, 2, 2, 3, 2, 2, 3),
    (55, 1, 2, 2, 12, 3, 2, 2, 3),
    (56, 1, 2, 2, 2, 2, 13, 3),
    (57, 1, 2, 2, 2, 2, 12, 3),
    (58, 1, 2, 2, 4, 12, 2, 3, 2, 3),
    (59, 1, 2, 2, 4, 12, 11, 3, 2, 2, 3),
    (60, 1, 2, 2, 2, 2, 4, 13, 3),
    (61, 1, 3, 2, 2, 11, 12, 3, 2, 2, 3),
}
REPEATED = {
    (62, 1, 3, 11, 3, 2, 2, 3, 5, 2, 2, 6, 6, 3),
    (63, 1, 2, 2, 11, 3, 5, 2, 2, 6, 7, 8, 6, 7, 8, 4, 3),
    (64, 1, 3, 11, 3, 11, 3, 2, 11, 3, 2, 3, 5, 11, 3, 2, 2, 3),
    (65, 1, 2, 2, 2, 2, 3, 11, 11, 11, 3, 5, 3),
    (66, 1, 3, 2, 2, 11, 3, 5, 2, 2, 6, 6, 11, 3),
}
SPLIT_COMMITS = {
    (67, 1, 3, 14, 3, 15, 14, 3, 15, 14, 3, 15, 14, 3, 15, 3),
    (68, 1, 3, 2, 14, 3, 15, 3, 5, 2, 2, 3),
    (69, 1, 3, 2, 2, 3, 2, 14, 5, 3, 15, 3),
    (70, 1, 3, 2, 14, 5, 3, 15, 2, 2, 3),
    (71, 1, 3, 2, 2, 2, 14, 5, 3, 15, 3),
    (72, 1, 3, 2, 2, 3, 2, 14, 5, 4, 15, 3),
    (73, 1, 2, 2, 2, 14, 4, 3, 15, 3),
    (74, 1, 2, 2, 2, 14, 15, 3),
    (75, 1, 3, 2, 2, 3, 2, 14, 5, 6, 3, 15, 3),
    (76, 1, 2, 2, 2, 14, 12, 3, 15, 3),
}
COMMIT_REOPENS = {
    (77, 1, 3, 14, 11, 2, 3, 2, 3, 2, 2, 3),
    (78, 1, 3, 2, 14, 3, 11, 2, 3, 5, 2, 2, 3),
    (79, 1, 3, 2, 2, 3, 14, 5, 11, 2, 3, 2, 3),
    (80, 1, 3, 2, 2, 3, 2, 14, 5, 3, 11, 2, 3),
    (81, 1, 3, 2, 11, 3, 2, 3, 2, 2, 3),
    (82, 1, 3, 2, 2, 3, 11, 3, 5, 2, 2, 3),
    (83, 1, 3, 2, 2, 3, 2, 5, 11, 3, 2, 3),
    (84, 1, 3, 2, 2, 3, 2, 2, 5, 3, 11, 3),
}
UNREADY_RETRIES = {
    (85, 1, 3, 2, 6, 3, 2, 3, 5, 4, 6, 3, 2, 2, 3),
    (86, 1, 3, 2, 2, 3, 6, 5, 11, 6, 3, 2, 2, 3),
}


def start_controls(logs):
    shallow = logs[15, 1, 2]
    skipped = logs[16, 1, 2]
    ahead = logs[17, 1, 2, 3]
    corrected = logs[24, 1, 2]
    return [
        changed(logs[11, 1, 2], 0, result=3),  # Synced to the installed origin.
        changed(logs[11, 1, 2], result=7),  # Rejected the initial switch record.
        changed(logs[23, 1, 2], result=6),  # Trusted a nonzero switch Comet hash.
        changed(logs[12, 1], result=2, root=1),
        changed(logs[13, 1], result=2, root=2),  # Applied s-2 at the cutoff.
        changed(logs[14, 1], result=1, base=0, root=0),
        changed(shallow, 0, result=1),  # Used genesis despite a later landing.
        changed(skipped, 0, result=2, base=6, root=8),  # Stale slot away from the parent path.
        skipped[:-1],
        changed(ahead, 0, result=3),  # Moved the EL while L1 lagged.
        changed(ahead, 1, latest=10),  # Mistook inclusion for finality.
        changed(ahead, 1, result=2, base=8, root=10),
        changed(ahead, result=4, base=0, root=0),  # Still blocked after the next poll.
        ahead[:-1],
        ahead[:1] + ahead[2:],
        *(changed(logs[mode, 1], result=2, base=8, root=10) for mode in (18, 19, 20, 22)),
        changed(logs[21, 1], base=10, root=12),  # Substituted the latest for the import.
        changed(corrected, 0, result=7),  # Safety halt before publication.
        changed(corrected, 0, base=8),  # Persisted the refused state.
        changed(corrected, 0, root=10),  # Published the refused start.
        changed(corrected, result=5, base=0, root=0),  # Blocked after correction.
        corrected[:-1],
    ]


def sync_controls(logs):
    normal = logs[1, 1, 2, 3, 4]
    retry = logs[2, 1, 2, 5, 2, 3, 4]
    saved = logs[3, 1, 2, 5, 3, 4]
    committed = logs[4, 1, 2, 3, 5, 4]
    partial = logs[5, 1, 6, 5, 2, 3, 4]
    return [
        changed(normal, 0, head=10),  # Old start at s.
        changed(normal, 0, root=8),  # Trust height confused with the base.
        changed(normal, 1, offline=10),
        changed(normal, 2, phase=2),  # Trusted below the landed tip.
        changed(normal, 2, offline=8),
        changed(normal, phase=1),
        normal[:-1],
        retry[:3] + retry[4:],  # Reused a store without a saved block.
        changed(retry, 2, root=0),
        changed(saved, 2, offline=8),
        changed(saved, 3, head=8),  # Handshake skipped the saved block.
        changed(committed, 3, root=10),  # Republished the root after committing s-1.
        changed(committed, 3, head=8),
        changed(partial, 1, installed=2),  # Prematurely installed the block store.
        changed(partial, 2, offline=0),  # Lost the marker before retrying.
        changed(partial, 3, installed=1),  # Retry left an incomplete home.
        partial[:3] + partial[4:],  # Started the node without rebuilding both stores.
    ]


def tip_controls(logs):
    direct = logs[6, 1, 2, 3, 4, 5, 8]
    delayed = logs[7, 1, 2, 3, 4, 5, 7, 8]
    return [
        changed(direct, 3, phase=1),  # Never matched before stopping.
        changed(direct, 4, root=10),  # Republished a consumed bootstrap root.
        changed(direct, 4, phase=2, target=10, pin=1),  # Kept the previous session's match.
        changed(direct, 4, target=10, pin=1),
        changed(direct, phase=1),
        changed(direct, pin=1),  # Ready on the original L1 block.
        changed(delayed, 4, installed=1),
        changed(delayed, 5, phase=0, target=0, pin=0),  # Lost even the proven target.
        changed(delayed, 5, phase=2),  # Trusted with the record still unavailable.
        changed(delayed, 5, pin=1),  # Continued to serve the previous session's target.
        changed(delayed, 5, offline=8),
        changed(delayed, phase=1),  # Retry did not restore readiness.
        changed(delayed, pin=3),  # Retried on a different L1 block.
        changed(delayed, head=11),  # Needed an extra commit.
        delayed[:5] + delayed[6:],
        delayed[:-1],
    ]


def ancestor_controls(logs):
    early, delayed, tip = (logs[key] for key in sorted(ANCESTORS))
    return [
        changed(early, 0, floor=8, root=10),  # Imported the tip instead of its ancestor.
        changed(early, 0, phase=1, target=10, pin=101, record=1),  # Inherited startup's lookup.
        changed(early, 1, target=8, pin=100),  # Confused the trust root with the latest target.
        changed(early, 2, record=0),  # Lost the record across the first commit.
        changed(early, 3, floor=0, root=0),
        changed(early, 4, phase=2),  # Commit at the imported height.
        changed(early, 5, phase=2),  # Poll at the imported height.
        changed(early, 6, head=10),
        changed(early, 7, phase=2),  # Still one block short.
        changed(early, 8, phase=2),  # Reached the target without a fresh comparison.
        changed(early, phase=1),
        early[:6] + early[8:],  # Jumped directly from 8 to 10.
        changed(delayed, 2, phase=2, target=8, pin=100, record=1),
        changed(delayed, 3, phase=0, target=0, pin=0),
        changed(delayed, 3, record=1),  # The lookup failed.
        changed(delayed, 4, phase=0, target=0, pin=0),  # Lost the known target on commit.
        changed(delayed, 5, record=0),  # Ignored the successful retry at 9.
        changed(delayed, 5, phase=2),
        changed(tip, 4, phase=2, target=10, pin=101, record=1),
        changed(tip, 5, phase=2),  # No record even though the head matches.
        changed(tip, record=0),
        tip[:-1],
    ]


def update_steps(rows):
    advance = next(i for i, row in enumerate(rows) if row.step == 5)
    poll = next(i for i, row in enumerate(rows) if i > advance and row.step in (3, 4))
    return advance, poll


def refresh_controls(logs):
    bad = []
    for key in REFRESH:
        rows = logs[key]
        advance, poll = update_steps(rows)
        bad.extend([
            changed(rows, 3, phase=1),  # Ignored the match at the first finalized target.
            changed(rows, advance, target=10, pin=101, phase=1, record=0),  # Refreshed without polling.
            changed(rows, advance, record=0),
            rows[:advance] + rows[advance + 1:],
            changed(rows, poll, target=8, pin=100, phase=2, record=1),  # Stale status after polling.
            changed(rows, poll, record=1 - rows[poll].record),
            changed(rows, phase=1),
            rows[:-1],
        ])
    early, late, direct, cached = (logs[key] for key in sorted(REFRESH))
    bad.extend([
        changed(early, 5, phase=2),  # Reused the match at 8 despite observing 10.
        changed(early, 7, phase=2),  # Held the record but only committed 9.
        changed(early, 8, phase=2),  # Trusted on commit without comparison.
        changed(late, 7, phase=2),  # Had block 10 but no record for it.
        changed(direct, 6, phase=1, target=10, pin=101, record=1),  # Adopted 10 on commit alone.
        changed(cached, 5, phase=2),  # A complete record still needs a local block.
        changed(cached, 6, record=0),
    ])
    return bad


def pin_controls(logs):
    bad = []
    for key in SAME_HEIGHT:
        rows = logs[key]
        advance, poll = update_steps(rows)
        bad.extend([
            changed(rows, advance, pin=101),  # Finality by itself updated the target.
            changed(rows, poll, pin=100),  # Kept the old L1 block after the poll.
            changed(rows, poll, record=1 - rows[poll].record),
            rows[:advance] + rows[advance + 1:],
        ])
    cached, ready, missing, again, paused, first = (logs[key] for key in sorted(SAME_HEIGHT))
    return bad + [
        changed(cached, 4, phase=2),  # An early record still needs a local match.
        changed(cached, 7, phase=2),
        changed(ready, phase=1),  # A later L1 block does not undo a match.
        changed(missing, 4, record=1),  # Finality did not fetch the missing record.
        changed(again, 7, phase=2),  # Both attempts to read the record failed.
        changed(paused, 8, pin=101),
        changed(paused, 9, pin=101),
        changed(first, 2, target=10, pin=101, phase=1),  # No poll yet.
    ]


def lag_controls(logs):
    bad = []
    for key in LAG:
        rows = logs[key]
        for i, row in enumerate(rows):
            if row.step == 10:
                # Neither the lower checkpoint nor the bootstrap root is a match.
                bad.append(changed(rows, i, phase=1, pin=99))
                bad.append(changed(rows, i, phase=2, pin=100, target=8, record=1))
            elif row.step == 9:
                # Same L1 answer, different result depending on the last observation.
                if row.pin == 100:
                    bad.append(changed(rows, i, phase=0, pin=0, target=0, record=0))
                    bad.append(changed(rows, i, target=10, pin=101))
                else:
                    bad.append(changed(rows, i, phase=2, target=8, record=1, pin=100))
                    bad.append(changed(rows, i, record=1 - row.record))
                bad.append(changed(rows, i, phase=1 if row.phase == 2 else 2))
    by_mode = {key[0]: logs[key] for key in LAG}
    return bad + [
        changed(by_mode[26], 4, phase=2),  # Kept the old match after observing 10.
        changed(by_mode[27], 3, phase=2),  # Reached 8 without a new poll.
        changed(by_mode[29], 7, phase=1, record=0),  # Failed to retry immediately.
        by_mode[30][:7] + by_mode[30][9:],  # Lost the delay while ready.
        changed(by_mode[32], 6, record=0),  # Ignored a successful retry.
        by_mode[33][:10] + by_mode[33][12:],  # Lost the second delay.
        changed(by_mode[34], 2, target=0, pin=0, phase=0, record=0),
    ]


def reopen_controls(rows):
    bad = []
    for i, row in enumerate(rows):
        if row.step != 11:
            continue
        old = rows[i - 1]
        bad.extend([
            changed(rows, i, head=old.head - 1),  # Rolled back a commit.
            changed(rows, i, floor=old.root),  # Replaced the execution base.
            changed(rows, i, root=0),  # Lost the saved root.
            changed(rows, i, published=0 if old.head == old.floor else old.root),
        ])
        # For two adjacent identical resets, editing either copy gives the same trace.
        if old.step != 11:
            bad.extend([
                rows[:i] + rows[i + 1:],
                rows[:i] + (row,) + rows[i:],
            ])
            if old.target:
                bad.append(changed(rows, i, phase=old.phase, target=old.target,
                                   record=old.record, pin=old.pin))
            else:
                # Mode 63 closes before the first poll. A saved root alone gives no match.
                bad.append(changed(rows, i, phase=2, target=old.root, record=1, pin=100))
    return bad


def resume_controls(logs):
    bad = [trace for key in RESUMES for trace in reopen_controls(logs[key])]
    by_mode = {key[0]: logs[key] for key in RESUMES}
    return bad + [
        changed(by_mode[36], published=0),  # A later commit removed the startup file.
        changed(by_mode[37], 4, phase=2, target=8, record=1, pin=100),  # Matched on commit.
        changed(by_mode[38], 5, phase=1),  # Failed to match the existing head on the new poll.
        changed(by_mode[39], 7, phase=2, target=8, pin=100),  # Kept the previous session's pin.
        changed(by_mode[40], 6, phase=2),  # Already ready before the first poll.
        changed(by_mode[41], 7, phase=0, target=0, record=0, pin=0),  # Kept the old timer.
        changed(by_mode[42], 9, phase=2, record=1),  # Reused the old record for the same landing.
        changed(by_mode[43], 5, target=8, pin=100),
        changed(by_mode[44], phase=1, record=0),
        changed(by_mode[48], 4, published=0),  # The intervening commit withdrew the file.
        changed(by_mode[49], published=0),  # A second base restart hid the file.
        changed(by_mode[50], 10, phase=0, target=0, record=0, pin=0),  # Inherited backoff.
        changed(by_mode[51], 10, phase=2, target=8, pin=100),  # Kept the earlier match.
        changed(by_mode[52], 7, phase=2, record=1),  # Restored a previous worker's record.
        changed(by_mode[53], 7, phase=2, target=10, record=1, pin=101),  # Polled before restarting.
    ]


def in_flight_controls(logs):
    bad = []
    for key in IN_FLIGHT:
        rows = logs[key]
        bad.extend(reopen_controls(rows))
        i, = (n for n, row in enumerate(rows) if row.step in {12, 13})
        reply = rows[i]
        following = next(n for n in range(i + 1, len(rows)) if rows[n].step == 3)
        bad.extend([
            changed(rows, i, pin=101),  # Used the block that finalized during the request.
            changed(rows, i, record=1 - reply.record),
            changed(rows, i, phase=1 if reply.phase == 2 else 2),
            rows[:i] + rows[i + 1:],
            changed(rows, following, pin=100),  # The next poll reused the old L1 view.
            changed(rows, following, record=0),
        ])
    by_mode = {key[0]: logs[key] for key in IN_FLIGHT}
    return bad + [
        changed(by_mode[54], 1, target=10),  # Combined the old pin with the new checkpoint.
        changed(by_mode[55], 4, phase=2, target=8),  # Kept the old match after the new proof.
        changed(by_mode[56], 5, target=10, record=1, pin=101, phase=2),
        changed(by_mode[58], 5, target=10),  # A commit alone advanced the observed checkpoint.
        changed(by_mode[59], 6, phase=2, target=8, record=1, pin=100),  # Reused the old match.
        changed(by_mode[60], 6, record=1, phase=2),  # The second request also lacked a record.
        changed(by_mode[61], 4, target=8, pin=100, record=1),  # Reused a prior session's proof.
    ]


def repeated_controls(logs):
    bad = []
    for key in REPEATED:
        rows = logs[key]
        bad.extend(reopen_controls(rows))
        for i, row in enumerate(rows):
            if row.step in {6, 7, 8}:
                # Neither a missed read nor expiry alone replaces the earlier match.
                bad.extend([
                    changed(rows, i, phase=1, target=10, pin=101, record=0),
                    changed(rows, i, phase=0, target=0, pin=0, record=0),
                ])
        bad.append(changed(rows, phase=2, target=8, pin=100))
    repeated, missing, mixed, consecutive, immediate = (logs[k] for k in sorted(REPEATED))
    return bad + [
        repeated[:10] + repeated[11:],  # Collapsed two failed attempts into one.
        changed(missing, 14, phase=2, record=1),  # Accepted the new target without a record.
        changed(mixed, 6, published=0),  # Withdrew the file on commit.
        changed(mixed, 13, target=8, phase=2, pin=100),  # Reused the previous session's match.
        changed(consecutive, 9, phase=0, target=0, record=0, pin=0),
        changed(immediate, 12, phase=0, target=0, record=0, pin=0),  # Retained the old delay.
    ]


def split_controls(logs):
    bad = []
    for key in SPLIT_COMMITS:
        rows = logs[key]
        for i, row in enumerate(rows):
            if row.step == 14:
                bad.extend([
                    changed(rows, i, head=row.head + 1),  # Published the pending height.
                    rows[:i] + rows[i + 1:],  # Accepted a commit without FinalizeBlock.
                ])
            elif row.step == 15:
                bad.extend([
                    changed(rows, i, head=row.head - 1),  # Kept the old head after Commit.
                    changed(rows, i, phase=2),  # Committing alone matched the checkpoint.
                ])
    by_mode = {key[0]: logs[key] for key in SPLIT_COMMITS}
    return bad + [
        changed(by_mode[67], 12, phase=2),  # Matched the pending block at 10.
        changed(by_mode[68], 4, phase=2),  # Matched the pending block at 8.
        changed(by_mode[69], 8, phase=2, head=10),  # Compared L1 with pending instead of committed.
        changed(by_mode[70], 5, target=8, pin=100),  # Did not read the new L1 block in the gap.
        changed(by_mode[71], 7, pin=100),  # The checkpoint stayed at 10 but the L1 block changed.
        changed(by_mode[72], 9, record=1),  # Commit filled in a missing record.
        changed(by_mode[73], 6, record=0),  # A second poll could not read it before Commit.
        changed(by_mode[74], 5, phase=1, target=10, record=1, pin=101),  # Invented a first poll.
        changed(by_mode[75], 8, phase=1, target=10, pin=101),  # Observed a failed read.
        changed(by_mode[76], 5, phase=1, target=10, pin=101),  # Used the pin that arrived mid-read.
    ]


def commit_reopen_controls(logs):
    bad = []
    for key in COMMIT_REOPENS:
        rows = logs[key]
        bad.extend(reopen_controls(rows))
        restart = key.index(11) - 1
        head = rows[restart].head
        if 14 in key:
            pending = key.index(14) - 1
            bad.extend([
                changed(rows, pending, head=head + 1),  # Published a pending result.
                changed(rows, restart, head=head + 1),  # Adopted the EL head on reopen.
                changed(rows, restart + 1, head=head),  # Skipped the saved decision.
                rows[:restart + 1] + rows[restart + 2:],
            ])
        else:
            commit = max(i for i in range(restart) if rows[i].step == 2)
            bad.extend([
                changed(rows, commit, head=head - 1),  # Exposed Comet state instead of app state.
                changed(rows, restart + 1, head=head + 1),  # Applied the decision twice.
            ])
    return bad


def unready_controls(logs):
    catching, fresh = (logs[key] for key in sorted(UNREADY_RETRIES))
    return reopen_controls(fresh) + [
        changed(catching, 3, record=0),  # Lost a cached record on a failed finalized read.
        changed(catching, 4, phase=2),  # A retry matched a target above the local head.
        changed(catching, 8, phase=2, target=8, record=1, pin=100),
        changed(catching, 9, record=1),  # Failure to read finality recovered a missing record.
        changed(catching, 10, record=0),  # Unready failure postponed the next record read.
        changed(fresh, 5, phase=0, target=0, record=0, pin=0),
        changed(fresh, 8, phase=2, target=8, record=1, pin=100),  # Inherited the old match.
        changed(fresh, 9, phase=0, target=0, record=0, pin=0),  # Inherited the old timer.
        changed(fresh, 9, target=8, pin=100),
    ]


def join_controls(logs):
    paused, waiting, unknown, commits, finality = (logs[key] for key in sorted(RETRIES))
    bad = (ancestor_controls(logs) + refresh_controls(logs) + pin_controls(logs)
           + lag_controls(logs) + resume_controls(logs) + in_flight_controls(logs)
           + repeated_controls(logs) + split_controls(logs) + commit_reopen_controls(logs)
           + unready_controls(logs))
    return bad + [
        changed(paused, 5, phase=1, target=10, pin=101, record=0),  # No new target was observed.
        changed(paused, 6, phase=0, target=0, pin=0, record=0),  # Dropped the match during backoff.
        changed(paused, 7, target=10, pin=101, phase=1, record=1),  # The timer alone triggered a read.
        changed(paused, 8, target=8, pin=100, phase=2),  # Did not refresh at the deadline.
        paused[:6] + paused[7:],
        paused[:7] + paused[8:],
        changed(waiting, 6, target=8, pin=100, phase=2, record=1),  # Reverted to an older result.
        changed(waiting, 7, record=0),  # Delayed the retry despite being unready.
        changed(unknown, 1, phase=1, target=8, pin=100),
        changed(unknown, 2, phase=0, target=0, pin=0, record=0),
        changed(unknown, 5, phase=1),  # Never matched the first checkpoint.
        changed(commits, 6, head=8),  # A paused trust worker stalled replay.
        changed(commits, 7, target=10, pin=101),  # Commit refreshed the target on its own.
        changed(commits, 8, phase=1),
        commits[:6] + commits[7:],
        changed(finality, 5, target=10, pin=101, phase=1, record=0),  # Advanced during backoff.
        changed(finality, 8, record=1),  # Reused the old record for the new target.
        changed(finality, 8, target=8, pin=100, phase=2, record=1),
        changed(finality, 10, phase=2),
    ]


def socket_controls(logs):
    bad = join_controls(logs)
    for key, rows in logs.items():
        if key in COMMIT_REOPENS or key in SPLIT_COMMITS:
            # These schedules have controls on both sides of Commit.
            continue
        if key in RESUMES:
            # A ready node still has to match the newer checkpoint after replay.
            bad.append(changed(rows, phase=2, target=8, record=1, pin=100))
        if key[0] == 42:
            # Either pair of pins ends at 10. Only the intermediate reads
            # distinguish the repeated landing from a change of checkpoint.
            bad.append(tuple(r._replace(target=8) if r.pin == 100 else r for r in rows))
        first = next(i for i, row in enumerate(rows) if row.step == 2)
        bad.extend([
            changed(rows, first, head=6),  # The saved block remained unapplied.
            changed(rows, first, head=8),  # The handshake skipped a commit.
            rows[:first] + rows[first + 1:],
            changed(rows, first, phase=2, target=8, record=1, pin=100),
        ])
    return bad


def compare_socket(client, jar, model, traces):
    def observe(inputs):
        logs = replay(client, "ancestry::socket::replay", inputs, suite="landed", ignored=True)
        return index([typed(rows, AncestorRow) for rows in logs], model.keys())

    native = observe(None)
    driven = observe(model.keys())
    compare(jar, "JoinRefresh", "AncestorTrace", AncestorRow, model, driven, native,
            socket_controls, traces, peer="Comet/ABCI")


def stage_sync(root, revision):
    client = stage(root, revision)
    tests = client / "crates/abci/src/app/tests"
    (tests / "landed").mkdir()
    with (tests / "landed.rs").open("a") as out:
        for name in ("boundaries", "sync", "ancestry"):
            shutil.copyfile(HERE / f"{name}.rs", tests / "landed" / f"{name}.rs")
            out.write(f"\nmod {name};\n")
    ancestry = tests / "landed" / "ancestry"
    ancestry.mkdir()
    for name in ("worker", "socket"):
        shutil.copyfile(HERE / f"ancestry_{name}.rs", ancestry / f"{name}.rs")
    build_launcher(client, extra=("sync_test.go", "ancestor_test.go"))
    return client


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of both clients")
    parser.add_argument("--traces", action="store_true", help="print independent client observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna checkpoint startup at {revision}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage_sync(Path(temp), revision)
        for scenario, module, row, schedules, test, controls in (
            ("StateSync", "StartTrace", StartRow, STARTS, "boundaries::replay", start_controls),
            ("StateSync", "SyncTrace", SyncRow, REPLAYS, "sync::replay", sync_controls),
            ("HaltedJoin", "SyncTrace", SyncRow, TIP_REPLAYS, "sync::replay_tip", tip_controls),
            ("JoinRefresh", "AncestorTrace", AncestorRow,
             ANCESTORS | REFRESH | RETRIES | SAME_HEIGHT | LAG | RESUMES | IN_FLIGHT
             | REPEATED | SPLIT_COMMITS | COMMIT_REOPENS | UNREADY_RETRIES,
             "ancestry::replay", join_controls),
        ):
            model = index(tlc(jar, scenario, module=module, row_type=row), schedules)

            def observe(inputs):
                logs = replay(client, test, inputs, suite="landed", ignored=module == "SyncTrace")
                return index([typed(rows, row) for rows in logs], schedules)

            # The reverse pass uses the fixtures' own schedules. Only action
            # identifiers from TLC, never expected verdicts, enter the forward run.
            independent = observe(None)
            actual = observe(model.keys())
            compare(jar, scenario, module, row, model, actual, independent, controls, args.traces)
            if module == "AncestorTrace":
                compare_socket(client, jar, model, args.traces)


if __name__ == "__main__":
    main()
