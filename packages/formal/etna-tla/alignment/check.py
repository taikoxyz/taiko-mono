"""Compare Etna settlement and recovery races with a pinned Inbox in both directions."""

import argparse
import io
import json
import os
import re
import shutil
import subprocess
from collections import namedtuple
from contextlib import contextmanager
from enum import IntEnum
from itertools import combinations, permutations
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

HERE = Path(__file__).resolve().parent
TRACE_SUPPORT = (
    HERE / "AdmissionTrace.tla", HERE / "RecoveryCommittee.tla",
    HERE / "AnchorClock.tla", HERE / "UpgradeSchedule.tla", HERE / "ArchiveTrace.tla",
    HERE / "CutoverTrace.tla", HERE / "ShutdownSample.tla", HERE / "RejoinTrace.tla",
    HERE / "WaitInputs.tla", HERE / "LateInputs.tla", HERE / "SuccessorSteps.tla",
    HERE / "RosterSteps.tla", HERE / "AheadSteps.tla", HERE / "CatchUpSteps.tla",
    HERE / "ReorgTrace.tla", HERE / "PeerPoolTrace.tla", HERE / "ResubmitTrace.tla", HERE / "PressureSteps.tla",
    HERE / "LanderStep.tla", HERE / "PenaltyTrace.tla", HERE / "RecoveryReorgTrace.tla",
    HERE / "RecoveryViewsTrace.tla", HERE / "RecoveryReturnTrace.tla",
    HERE / "RecoveryRosterTrace.tla", HERE / "RecoveryOfflineTrace.tla",
)
ROOT = HERE.parents[3]
PROTOCOL = ROOT / "packages/protocol"
REVISION = "7de6b358ee250178aa9e867efa6304ca6768b9a6"
PROGRESS = {
    "PersistenceTrace": "DiskProgress",
    "PromotionTrace": "PromotionProgress",
    "KeyRetryTrace": "RetryProgress",
    "RunnerLoopTrace": "LoopProgress",
    "CollectionTrace": "CollectionProgress",
    "ReferenceTrace": "ReferenceProgress",
    "ThreeLanderTrace": "ThreeProgress",
    "ResubmitTrace": "ResubmitProgress",
    "PeerPoolTrace": "PeerImportProgress",
    "PeerHeadTrace": "HeadProgress",
    "ReorgTrace": "ReorgProgress",
    "SnapshotReorgTrace": "ScanProgress",
    "FinalReorgTrace": "ViewProgress",
    "RecoveryReorgTrace": "RecoveryProgress",
    "RecoveryNodeTrace": "NodeProgress",
    "RecoveryVoteTrace": "VoteProgress",
    "RecoveryQuorumTrace": "QuorumProgress",
    "RecoveryRoundsTrace": "RoundsProgress",
    "RecoveryFreshTrace": "FreshProgress",
    "RecoveryConfirmTrace": "ConfirmProgress",
    "RecoveryRolloverTrace": "RolloverProgress",
    "RecoveryFinalityTrace": "FinalityProgress",
    "RecoveryStoreTrace": "StoreProgress",
    "RecoveryEngineTrace": "EngineProgress",
    "RecoveryJointTrace": "JointProgress",
    "RecoveryCatchupTrace": "CatchupProgress",
    "RecoveryReturnTrace": "ReturnProgress",
    "RecoveryViewsTrace": "ViewsProgress",
    "RecoveryBranchTrace": "BranchProgress",
    "RecoveryWeightTrace": "WeightProgress",
    "RecoveryThresholdTrace": "ThresholdProgress",
    "RecoveryRosterTrace": "RosterProgress",
    "RecoveryOfflineTrace": "OfflineProgress",
    "RecoveryKeyReturnTrace": "KeyProgress",
    "RecoveryLagTrace": "LagProgress",
    "LanderReorgTrace": "LanderProgress",
    "ProofSuccessTrace": "SuccessProgress",
    "HostRestartTrace": "HostProgress",
    "SameBlockTrace": "BlockProgress",
    "PendingTrace": "PendingProgress",
}
Row = namedtuple("Row", "p h trial status checkpoint generation nonce "
                        "parent40 parent41 parent42 parent43 parent44 start generation42 parent45")


# Share the trial numbers with TLC. The independent Forge schedules use
# Solidity enum members, so each trial must agree by name and number.
class Trial(IntEnum):
    original = 0
    writeFailure = 1
    gap = 2
    short = 3
    wrongEL = 4
    wrongComet = 5
    suffix = 6
    parentComet = 7
    interior = 8
    recover = 9
    invalidate = 10
    expire = 11
    fresh = 12


# Pin only inputs, never verdicts.
TO_42 = (41, 42, Trial.original)
TO_43 = (41, 43, Trial.original)
TO_44 = (41, 44, Trial.original)
VIA_42 = (TO_42, (42, 43, Trial.original))
SETTLEMENT = {
    1: (*VIA_42, TO_44),
    2: (TO_44, TO_43),
    3: (TO_43, TO_43),
    4: (TO_42, (41, 44, Trial.writeFailure)),
    5: (TO_43, (42, 44, Trial.gap)),
    6: (TO_42, (41, 44, Trial.short)),
    7: (TO_42, (41, 44, Trial.wrongEL)),
    8: (*VIA_42, (41, 44, Trial.wrongComet)),
    9: (TO_43, (41, 44, Trial.suffix)),
    10: ((41, 44, Trial.parentComet),),
    11: ((41, 43, Trial.interior),),
    12: (TO_44, (41, 43, Trial.writeFailure)),
}

RECOVER = (41, 0, Trial.recover)
INVALIDATE = (0, 0, Trial.invalidate)
EXPIRE = (0, 0, Trial.expire)
FRESH = (41, 42, Trial.fresh)
BEFORE_START = (40, 44, Trial.original)
RACES = {
    13: (TO_44, RECOVER),
    14: (RECOVER, TO_44),
    15: (RECOVER, BEFORE_START),
    16: (INVALIDATE, RECOVER, TO_44),
    17: (EXPIRE, RECOVER, TO_44),
    18: (RECOVER, TO_44, FRESH),
    19: (RECOVER, FRESH, TO_44),
    20: ((41, 44, Trial.writeFailure), RECOVER, FRESH),
    21: (EXPIRE, INVALIDATE, TO_44, RECOVER),
    22: (INVALIDATE, EXPIRE, RECOVER, TO_44),
    23: (RECOVER, FRESH, BEFORE_START),
}
PUBLISH_42 = (40, 42, Trial.original)
RECOVER_42 = (42, 0, Trial.recover)
TO_45 = (42, 45, Trial.original)
COMMITS = {
    24: (PUBLISH_42, RECOVER_42, TO_45),
    25: (PUBLISH_42, TO_45, RECOVER_42),
}
# The model's SANY check imports this module without the Forge runner's
# Python 3.10 requirements.
INDEPENDENT = {**SETTLEMENT, **RACES, **COMMITS}


def run(command, cwd, *, timeout=180, **kwargs):
    result = subprocess.run(command, cwd=cwd, text=True, stdout=subprocess.PIPE,
                            timeout=timeout, **kwargs)
    if result.returncode:
        # Forge puts the assertion first. TLC can print many histories before
        # the error and thousands of lines of counterexample states after it.
        detail = result.stdout
        if (command[0] == "java" and "\nError:" in detail
                and "Parsing or semantic analysis failed" not in detail):
            detail = detail[detail.index("\nError:") + 1:]
        if len(detail) > 4000:
            detail = detail[:1000] + "\n...\n" + detail[-3000:]
        raise SystemExit(f"{command[0]} failed ({result.returncode})\n{detail}")
    return result.stdout


def trace_data(scenario, logs):
    names = ", ".join(json.dumps(Trial(i).name) for i in range(len(Trial)))
    data = ""
    if logs is not None:
        data = ",\n".join(json.dumps(log).replace("[", "<<").replace("]", ">>")
                          for log in logs)
    return (
        "---- MODULE TraceData ----\n"
        f'TraceScenario == "{scenario}"\n'
        f"Exporting == {'TRUE' if logs is None else 'FALSE'}\n"
        f"TrialNames == <<{names}>>\n"
        f"Logs == {{{data}}}\n====\n"
    )


def check_modules(jar, sources):
    """Check all projections against the same model, without exploring their states."""
    modules = sorted(HERE.glob("*Trace.tla"))
    configs = {path.stem for path in HERE.glob("*Trace.cfg")}
    if not modules or {path.stem for path in modules} != configs:
        raise SystemExit("Expected a matching .tla and .cfg for every alignment trace")
    with TemporaryDirectory() as temp:
        for name, source in sources.items():
            Path(temp, name).write_bytes(source)
        for path in (*TRACE_SUPPORT, *modules):
            shutil.copyfile(path, Path(temp, path.name))
        Path(temp, "TraceData.tla").write_text(trace_data("Settlement", None))
        output = run(["java", f"-Djava.io.tmpdir={temp}", "-Xmx256m", "-cp", str(jar),
                      "tla2sany.SANY", *(path.name for path in modules)],
                     temp, stderr=subprocess.STDOUT)
    # SANY 2.1 may report a name collision, continue with the next file
    # and exit zero. Check diagnostics *and* completion of every module.
    lines = output.splitlines()
    for i, line in enumerate(lines):
        if line.startswith(("Semantic errors:", "*** Errors:", "*** Abort")):
            raise SystemExit("\n".join(lines[max(0, i - 2):i + 30]))
    seen = {line.split()[-1] for line in lines if line.startswith("Semantic processing of module ")}
    if configs - seen:
        raise SystemExit(f"SANY missed {sorted(configs - seen)}\n{output[-1000:]}")
    print(f"SANY checked {len(modules)} alignment modules", flush=True)


@contextmanager
def trace_run(jar, scenario, module, logs):
    """Stage an isolated projection and the command to evaluate it."""
    with TemporaryDirectory() as temp:
        root = Path(temp)
        for path in [*HERE.parent.glob("*.tla"), *TRACE_SUPPORT, *HERE.glob(f"{module}.*")]:
            shutil.copyfile(path, root / path.name)
        if logs is None and module in PROGRESS:
            require_property(module, (root / f"{module}.cfg").read_text())
        (root / "TraceData.tla").write_text(trace_data(scenario, logs))
        # Concurrent JVMs otherwise extract and delete the same standard TLA+ modules.
        yield root, ["java", f"-Djava.io.tmpdir={temp}", "-Xmx256m", "-XX:+UseParallelGC",
                     "-cp", str(jar), "tlc2.TLC", "-workers", "1", module]


def require_property(module, config):
    # TLC does not name the violated temporal property. Allow only the
    # single expected property and the state directives these traces use.
    expected = f"PROPERTY {PROGRESS[module]}"
    lines = [line.strip() for line in config.splitlines() if line.strip()]
    state = r"(SPECIFICATION|INVARIANT) \w+|CONSTANT Scenario <- TraceScenario|CHECK_DEADLOCK FALSE"
    if [line for line in lines if not re.fullmatch(state, line)] != [expected]:
        raise SystemExit(f"Expected only {expected} in {module}.cfg")


def temporal_complete(output):
    return any(line.startswith("Finished checking temporal properties in ")
               for line in output.splitlines())


def require_temporal(module, output):
    if module in PROGRESS and not temporal_complete(output):
        raise SystemExit(f"Incomplete temporal check for {module}")


def tlc(jar, scenario, logs=None, *, module="SettlementTrace", row_type=Row):
    """Export histories, or constrain Next to prefixes of observed histories."""
    with trace_run(jar, scenario, module, logs) as (root, command):
        output = run(command, root)
    if "Model checking completed. No error has been found." not in output:
        raise SystemExit(f"Incomplete TLC run\n{output[-1000:]}")

    if logs is None:
        require_temporal(module, output)
    return parse_traces(output, row_type)


def parse_traces(output, row_type):
    """Decode the distinct public histories from a completed TLC run."""
    # Many paths through internal node steps have the same public history.
    traces = set()
    for line in output.splitlines():
        if line.startswith('"ETNA '):
            payload = json.loads(line).removeprefix("ETNA ")
            rows = json.loads(payload.replace("<<", "[").replace(">>", "]"))
            if not rows or any(len(row) != len(row_type._fields) or
                               any(type(x) is not int or x < 0 for x in row) for row in rows):
                raise SystemExit(f"Malformed TLC observation {line}")
            traces.add(tuple(row_type(*row) for row in rows))
    return traces


def schedule(trace):
    return tuple(row[:3] for row in trace[1:])


def settlement_inputs():
    from itertools import pairwise

    # Include an unavailable signal writer even when a competitor has already won.
    expected = set()
    for n in range(4):
        for cuts in combinations((42, 43, 44), n):
            prefix = tuple((p, h, Trial.original) for p, h in pairwise((41, *cuts)))
            for tip in (43, 44):
                for trial in (Trial.original, Trial.writeFailure):
                    expected.add((*prefix, (41, tip, trial)))
    for tip in (43, 44):
        for trial in (Trial.parentComet, Trial.interior):
            expected.add(((41, tip, trial),))
    for prefix, tip in (((TO_42,), 43), ((TO_42,), 44), ((TO_43,), 44), (VIA_42, 44)):
        for trial in (Trial.short, Trial.wrongEL, Trial.wrongComet, Trial.suffix):
            expected.add((*prefix, (41, tip, trial)))
    # The gap packet replaces either saved packet with the same concrete request.
    expected.add((TO_43, (42, 44, Trial.gap)))
    return expected


def race_inputs():
    # Expiry and invalidation are optional and can only precede recover.
    # The saved packet may arrive on either side of any of those steps.
    expected = set()
    for parent in (40, 41):
        for trial in (Trial.original, Trial.writeFailure):
            saved = (parent, 44, trial)
            for before in ((), (INVALIDATE,), (EXPIRE,), (INVALIDATE, EXPIRE)):
                for order in permutations((*before, RECOVER, saved)):
                    if all(order.index(op) < order.index(RECOVER) for op in before):
                        expected.add(order)
            # A successful recovery also enables a generation-1 landing.
            expected.add((RECOVER, FRESH, saved))
            expected.add((RECOVER, saved, FRESH))
            if trial == Trial.writeFailure:
                expected.add((saved, RECOVER, FRESH))
    return expected


def export(jar, scenario, expected):
    traces = tlc(jar, scenario)
    actual = set(map(schedule, traces))
    if len(traces) != len(expected) or actual != expected:
        raise SystemExit(f"Expected one history per input schedule, got {len(traces)}. "
                         f"Missing {expected - actual}, extra {actual - expected}")
    return sorted(traces)


@contextmanager
def protocol(revision, fixture=None):
    """Stage the requested contract tree and an optional Forge test."""
    source = subprocess.check_output(
        ["git", "archive", "--format=zip", f"{revision}:packages/protocol",
         "contracts", "test", "foundry.toml", "package.json"], cwd=ROOT, timeout=60,
    )
    with TemporaryDirectory() as temp:
        work = Path(temp)
        with ZipFile(io.BytesIO(source)) as archive:
            archive.extractall(work)
        if (work / "package.json").read_bytes() != (PROTOCOL / "package.json").read_bytes():
            raise SystemExit("Use a checkout with the same protocol package.json as the target")
        (work / "node_modules").symlink_to((PROTOCOL / "node_modules").resolve(strict=True))
        if fixture is not None:
            (work / "alignment").mkdir()
            shutil.copyfile(HERE / fixture, work / "alignment" / fixture)
        yield work


def forge(revision, cases):
    """Compile once and keep each Forge test transaction under its gas limit."""
    with protocol(revision, "InboxTrace.t.sol") as work:
        observed = {}
        for test, inputs in (("test_inboxTrace", SETTLEMENT | RACES), ("test_commitTrace", COMMITS)):
            observed.update(forge_batch(work, test, inputs))
            # Only CommitRefresh starts from 40 with a landing at 42.
            items = [(key, trace) for key, trace in cases.items()
                     if (schedule(trace)[0] == PUBLISH_42) == (test == "test_commitTrace")]
            # A case has at most five observations. Never split its history.
            for start in range(0, len(items), 24):
                observed.update(forge_batch(work, test, inputs, dict(items[start:start+24])))
        return observed


def forge_batch(work, name, inputs, batch=None):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if batch is None:
        env.pop("ETNA_CALLS", None)
    else:
        # Send only case boundaries and action inputs, never outcomes.
        env["ETNA_CALLS"] = ",".join(str(x) for key, trace in batch.items()
                                     for row in trace for x in (key, *row[:3]))
    output = run(
        ["forge", "test", "--offline", "-vv", "--json", "--match-contract", "^InboxTraceTest$",
         "--match-test", rf"^{name}\(\)$"],
        work, env=env,
    )
    suite = json.loads(output)["alignment/InboxTrace.t.sol:InboxTraceTest"]
    test = suite["test_results"][f"{name}()"]
    if test["status"] != "Success":
        raise SystemExit(f"Inbox trace test did not pass: {test['status']}")
    return observations(test["decoded_logs"], inputs if batch is None else batch)


def observations(lines, expected):
    observed = {}
    for line in lines:
        if line.startswith("ETNA|"):
            fields = line.split("|")[1:]
            if len(fields) != len(Row._fields) + 1 or not all(field.isdecimal() for field in fields):
                raise SystemExit(f"Malformed Forge observation {line}")
            key, *row = map(int, fields)
            observed.setdefault(key, []).append(Row(*row))
    if observed.keys() != expected.keys():
        raise SystemExit(f"Expected Forge cases {sorted(expected)}, got {sorted(observed)}")
    return observed


def compare(observed, cases):
    for key, expected in cases.items():
        actual = tuple(observed[key])
        if actual != expected:
            raise SystemExit(f"Case {key} differs\nTLC   {expected}\nForge {actual}")
    logs = {key: tuple(observed[key]) for key in INDEPENDENT}
    for key, expected in INDEPENDENT.items():
        if schedule(logs[key]) != expected:
            raise SystemExit(f"Missing or changed independent Forge calls in case {key}")
    return logs


def changed(trace, step=-1, **fields):
    rows = list(trace)
    rows[step] = rows[step]._replace(**fields)
    return tuple(rows)


def settlement_controls(logs):
    first = logs[1]
    return [
        changed(first, 1, checkpoint=41, parent42=0),
        changed(logs[2], status=0),
        first[:-1],
        changed(logs[4], parent44=42),  # Partial write after failed save.
        changed(logs[12], status=6),  # Already settled before the failed save.
    ]


def race_controls(logs):
    return [
        logs[13][:-1],  # Missing recovery attempt.
        logs[14][:-1],  # Missing saved submission.
        changed(logs[13], start=44),  # Failed recovery changed the start.
        changed(logs[14], 1, nonce=0),
        changed(logs[16], 1, generation=1),  # Invalidation alone changed generation.
        changed(logs[17], 2, status=0),  # Expired authorization accepted.
        changed(logs[18], generation42=0),  # New record in the old generation.
        changed(logs[19], status=5),  # Wrong frontier reported as proof rejection.
        changed(logs[21], status=9),  # Checkpoint mismatch precedes nonce mismatch.
        changed(logs[22], 3, status=10),  # Nonce mismatch precedes expiry.
    ]


def commit_controls(logs):
    recovered, landed = logs[24], logs[25]
    return [
        changed(recovered, 1, parent42=41),  # Invented a landing at 41.
        changed(recovered, 2, generation42=1),  # Relabeled the retained landing.
        changed(recovered, status=7),  # The parent at the new start is still valid.
        changed(recovered, status=0, checkpoint=45, parent45=42),  # Accepted the old statement.
        changed(recovered, parent45=42),  # Rejection left a partial landing.
        changed(landed, 2, parent45=40),
        changed(landed, status=0, generation=1, nonce=1, start=45),  # Stale authorization used.
        landed[:-1],  # Omitted the recovery attempt.
    ]


def replay(jar, scenario, logs, schedules, controls):
    actual = {logs[key] for key in schedules}
    matched = tlc(jar, scenario, [*actual, *controls])
    if matched != actual or matched.intersection(controls):
        raise SystemExit(f"Unmatched traces {actual - matched}\n"
                         f"Unexpected matches {matched.intersection(controls) | (matched - actual)}")
    print(f"{scenario} Forge -> TLC: {len(actual)} independent histories, "
          f"{len(controls)} negative controls rejected")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of the protocol")
    parser.add_argument("--traces", action="store_true", help="show independent Forge observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], HERE).strip()
    print(f"Etna Inbox at {revision}", flush=True)
    settlement = export(jar, "Settlement", settlement_inputs())
    races = export(jar, "RecoveryRace", race_inputs())
    commits = export(jar, "CommitRefresh", set(COMMITS.values()))
    cases = dict(enumerate(settlement + races + commits, start=100))
    logs = compare(forge(revision, cases), cases)
    for name, traces in (("Settlement", settlement), ("RecoveryRace", races), ("CommitRefresh", commits)):
        steps = [row for trace in traces for row in trace[1:]]
        expiries = sum(row.trial == Trial.expire for row in steps)
        print(f"{name} TLC -> Forge: {len(traces)} histories, {len(steps)-expiries} calls"
              + (f", {expiries} clock advances" if expiries else ""))
    if args.traces:
        for key, trace in logs.items():
            print(f"Forge case {key} ({' '.join(Row._fields)})")
            for row in trace:
                print("  ", *row)
    replay(jar, "Settlement", logs, SETTLEMENT, settlement_controls(logs))
    replay(jar, "RecoveryRace", logs, RACES, race_controls(logs))
    replay(jar, "CommitRefresh", logs, COMMITS, commit_controls(logs))


if __name__ == "__main__":
    main()
