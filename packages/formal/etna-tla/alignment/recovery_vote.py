"""Compare actual trust timer ticks, stock votes and the reopened stores on one schedule."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import restart
from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage

MODULE = "RecoveryVoteTrace"
SCENARIO = "RecoveryVote"
Row = namedtuple("Row", (*restart.OwnerRow._fields, "second", "reads", "evidence"))
ADMISSIONS = {
    "GenerationExit": restart.GENERATION_EXIT,
    "ProposalRefresh": restart.PROPOSAL_REFRESH,
    "CommitRefresh": restart.COMMIT_REFRESH,
}


def schedules():
    for group in ADMISSIONS.values():
        for key in group:
            if key[0] in (352, 412):
                yield (*key, 49)
            start = key.index(14) + 1
            # Step 23 publishes a newer checkpoint before the key starts.
            # Fail either the finalized read or the later landing record.
            for failure in ((46, 50) if 23 in key else (46,)):
                path = [*key[:start], failure, *key[start:]]
                if failure == 46:
                    path.insert(path.index(33 if 33 in key else 46) + 1, 47)
                if 29 not in key:
                    path.append(48)
                yield (*path, 49)


GRID = set(schedules())


def index(histories):
    return restart.index(histories, GRID)


def record_status(previous):
    """The new pin is already known, but the app cannot match it until it retries."""
    cut = next(i for i, row in enumerate(previous) if row.step == 14) + 1
    return previous[:cut] + tuple(
        row._replace(phase=3 if row.phase == 3 else 1, target=42) for row in previous[cut:])


def match_admission(previous, timed):
    """Check every original observation, including the predicted status change."""
    if previous.keys() != set.union(*ADMISSIONS.values()) or timed.keys() != GRID:
        raise SystemExit("Incomplete vote or admission grid")
    for key, rows in timed.items():
        old = tuple(restart.OwnerRow(*r[:10]) for r in rows if r.step < 46)
        original = (key[0], *(s for s in key[1:] if s < 46))
        reference = previous[original]
        if old != (record_status(reference) if 50 in key else reference):
            raise SystemExit(f"Timed history diverges from AdmissionTrace for {key}")


def observe(client, model=None):
    if model is not None and model.keys() != GRID:
        raise SystemExit("Missing timed vote schedules")
    cases = None if model is None else model.keys()
    histories = replay(client, "restart::handshake::recovery_vote::replay", cases, ignored=True)
    return index(restart.typed(rows, Row) for rows in histories)


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            if row.step in (46, 47, 48, 29, 49, 50):
                yield rows[:i] + rows[i+1:]
                yield changed(rows, i, second=row.second + 1)
                yield changed(rows, i, reads=row.reads + 1)
                yield changed(rows, i, evidence=int(row.evidence == 0))
            if row.step == 50:
                yield changed(rows, i, phase=2)
                yield changed(rows, i, target=40)
            if row.step in (27, 28, 31, 32, 34, 35, 36, 37, 49):
                yield changed(rows, i, disk=3 if row.disk != 3 else 6)
                # A nil and a block prevote have the same disk code. Swap
                # actual alternatives where both outcomes occur in the grid.
                swap = {8: 9, 9: 8, 10: 8, 13: 14, 14: 13, 15: 16, 16: 15,
                        35: 36, 36: 35, 37: 38, 38: 37, 39: 40, 40: 39}
                yield changed(rows, i, event=swap.get(row.event, row.event + 1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna Rust and Go at {revision}", flush=True)
    previous = {}
    for name, group in ADMISSIONS.items():
        histories = tlc(jar, name, module="AdmissionTrace", row_type=restart.OwnerRow)
        previous.update(restart.index(histories, group))
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    match_admission(previous, model)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        restart.build_launcher(client)
        native = observe(client)
        driven = observe(client, model)
    match_admission(previous, native)
    restart.compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls,
                    args.traces, peer="ABCI + CometBFT", control_batch=70)


if __name__ == "__main__":
    main()
