"""Compare checkpoint or signer histories on disposable local Docker devnets."""

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import time
from collections import namedtuple
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory, TemporaryFile
from uuid import uuid4

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from restart import compare, stock_consensus, typed

SCENARIO = "SnapshotDevnet"
MODULE = "DevnetTrace"
Row = namedtuple("Row", "app comet el anchor included finalized matched limit blocked parent")
CHECKPOINTS = (124, 125, 126)
Stake = namedtuple("Stake", "height snapshot total minimum signing following queued updates "
                           "checkpoint start full")
HEIGHTS = tuple(range(127, 141))
REPLAY = tuple(range(127, 139))
STEPS = {(8, 9), (9, 8)}
Turnover = namedtuple("Turnover", "height exit_height live live_total snapshot full stored total "
                                 "signing following queued updates checkpoint")
EXITS = {253, 254, 256}
WINDOWS = (("SeatTurnover", tuple(range(252, 261))), ("SeatRefresh", tuple(range(380, 389))))
TURNOVER_HEIGHTS = WINDOWS[0][1] + WINDOWS[1][1]
Penalty = namedtuple("Penalty", "height missed bit count eff held snapshot full total "
                               "signing following queued updates")
STOPS = {225: "at_store", 226: "after_store"}
RELEASE = tuple(range(225, 261))
PENALTY_HEIGHTS = (*RELEASE, 269, 270, *range(380, 387))
Eligibility = namedtuple("Eligibility", ("node", *Penalty._fields))
OFFLINE = {3: "shared_key", 5: "candidate_key"}
FIRST_STORE = tuple(range(117, 141))
RETURN_START = FIRST_STORE.index(134)


def index(histories):
    if len(histories) != 1:
        raise SystemExit("Expected exactly one checkpoint history")
    history, = histories
    included = tuple(row.included for row in history)
    first, held, last = CHECKPOINTS
    if included != (first, held, held, held, last):
        raise SystemExit(f"Unexpected checkpoint history {included}")
    # The two recovery observations at 125 do not plant another record.
    return {(included[0], included[1], included[-1]): history}


def stake_index(histories, expected):
    indexed = {}
    for history in histories:
        if tuple(row.height for row in history) != HEIGHTS:
            raise SystemExit("Missing or unordered committee observations")
        inputs = tuple(row.minimum for row in history if row.height in (137, 138))
        if inputs in indexed:
            raise SystemExit(f"Duplicate committee schedule {inputs}")
        indexed[inputs] = history
    if set(indexed) != expected:
        raise SystemExit(f"Unexpected committee schedules {set(indexed)}, expected {expected}")
    return indexed


def turnover_index(histories, expected, heights=TURNOVER_HEIGHTS):
    indexed = {}
    for history in histories:
        if tuple(row.height for row in history) != heights:
            raise SystemExit("Missing or unordered turnover observations")
        exit_at = history[-1].exit_height
        if (exit_at not in expected or exit_at in indexed or
                any(row.exit_height != (exit_at if row.height >= exit_at else 0)
                    for row in history)):
            raise SystemExit(f"Invalid exit history for {exit_at}")
        # Both windows belong to the same run. Only the heights advance
        # across the quiet interval. Rust checks the intervening decisions.
        if heights == TURNOVER_HEIGHTS:
            split = len(WINDOWS[0][1])
            previous, resume = history[split - 1:split + 1]
            if previous._replace(height=380, snapshot=380, checkpoint=368) != resume:
                raise SystemExit(f"Discontinuous seat history for {exit_at}")
        indexed[exit_at] = history
    if set(indexed) != expected:
        raise SystemExit(f"Unexpected exit heights {set(indexed)}, expected {expected}")
    return indexed


def turnover_model(jar, module):
    windows = []
    for scenario, heights in WINDOWS:
        histories = tlc(jar, scenario, module=module, row_type=Turnover)
        windows.append(turnover_index(histories, EXITS, heights))
    return turnover_index([windows[0][x] + windows[1][x] for x in EXITS], EXITS)


def compare_turnover(jar, module, model, driven, native, traces):
    start = 0
    for scenario, heights in WINDOWS:
        end = start + len(heights)
        windows = [{x: history[start:end] for x, history in group.items()}
                   for group in (model, driven, native)]
        compare(jar, scenario, module, Turnover, *windows, turnover_controls, traces)
        start = end


def penalty_index(histories, expected, heights=PENALTY_HEIGHTS):
    indexed = {}
    for history in histories:
        if tuple(row.height for row in history) != heights:
            raise SystemExit("Missing or unordered penalty observations")
        # The stop follows the last signed block. The first absence is
        # visible in its successor's successor, before any penalty is due.
        stop = next((row.height - 2 for row in history if row.missed), None)
        if stop not in expected or stop in indexed:
            raise SystemExit(f"Invalid or duplicate penalty schedule {stop}")
        indexed[stop] = history
    if set(indexed) != set(expected):
        raise SystemExit(f"Unexpected penalty schedules {set(indexed)}")
    return indexed


def release_prefix(logs):
    return {stop: rows[:len(RELEASE)] for stop, rows in logs.items()}


def penalty_model(jar, module):
    def export(scenario):
        return tlc(jar, scenario, module=module, row_type=Penalty)

    first = penalty_index(export("MissRelease"), STOPS, RELEASE)
    both = penalty_index(export("MissReturn"), STOPS)
    if first != release_prefix(both):
        raise SystemExit("Recovered history differs from the live release window")
    return both


def penalty_controls(logs):
    bad = []
    for stop, rows in logs.items():
        first = len(rows) == len(RELEASE)
        store = 256 if first else 384
        at = PENALTY_HEIGHTS.index(store)
        bad.extend([rows[:at] + rows[at + 1:], rows[:at + 1] + rows[at:], rows[:-1]])
        for field, value in rows[at]._asdict().items():
            bad.append(changed(rows, at, **{field: value ^ 1}))
        bad.append(changed(rows, at + 1, signing=rows[at].queued))
        bad.append(changed(rows, at + 2, signing=rows[at].signing))
        if first:
            # Charge the parent's miss too early, reset on a fee, use
            # flat deductions, or keep the released seat's bit alive.
            index = PENALTY_HEIGHTS.index
            bad.extend([changed(rows, index(stop + 1), missed=1, bit=1),
                        changed(rows, index(stop + 11), count=0),
                        changed(rows, index(stop + 21), eff=1600),
                        changed(rows, index(stop + 31), eff=1620),
                        changed(rows, index(stop + 32), bit=1)])
        else:
            bad.extend([changed(rows, len(RELEASE) - 1, full=128),
                        changed(rows, len(RELEASE), held=1),
                        changed(rows, len(RELEASE) + 1, held=0),
                        changed(rows, len(RELEASE) + 1, total=7500)])
    return bad


def eligibility_index(histories, expected):
    indexed = {}
    for trace in histories:
        if tuple(row.height for row in trace) != FIRST_STORE:
            raise SystemExit("Missing or unordered eligibility observations")
        node = trace[0].node
        if node not in expected or node in indexed or any(row.node != node for row in trace):
            raise SystemExit(f"Inconsistent or duplicate offline node {node}")
        indexed[node] = trace
    if set(indexed) != set(expected):
        raise SystemExit(f"Unexpected offline nodes {set(indexed)}")
    return indexed


def return_flags(trace):
    # Only the target's presence in the canonical commits for 133..139
    # is an input. The bitmap, charges and validator powers are outputs.
    return tuple(row.missed for row in trace[RETURN_START:])


def eligibility_model(histories):
    groups = {node: {} for node in OFFLINE}
    for trace in histories:
        if not trace or trace[0].node not in groups:
            raise SystemExit("Missing or unexpected offline node")
        node = trace[0].node
        eligibility_index([trace], {node})
        flags = return_flags(trace)
        if flags in groups[node]:
            raise SystemExit(f"Ambiguous return for node {node} and flags {flags}")
        groups[node][flags] = trace
    expected = set(product((0, 1), repeat=len(FIRST_STORE) - RETURN_START))
    for node, group in groups.items():
        if group.keys() != expected:
            raise SystemExit(f"Unexpected return schedules for node {node}")
    return groups


def select_eligibility(model, observed):
    if observed.keys() != model.keys():
        raise SystemExit("Missing or unexpected offline nodes")
    selected = {}
    for node, rows in observed.items():
        flags = return_flags(rows)
        if flags not in model[node] or all(flags):
            raise SystemExit(f"No confirmed return for node {node} with flags {flags}")
        selected[node] = model[node][flags]
    return selected


def eligibility_controls(logs):
    bad = []
    index = FIRST_STORE.index
    for node, rows in logs.items():
        at = index(128)
        for field, value in rows[at]._asdict().items():
            bad.append(changed(rows, at, **{field: value ^ 1}))
        first = index(119 if node == 3 else 131)
        bad.extend([rows[:first] + rows[first + 1:], rows[:first + 1] + rows[first:],
                    changed(rows, first - 1, missed=1, bit=1, count=1),
                    changed(rows, first, missed=0, bit=0, count=0),
                    changed(rows, index(129), signing=rows[at].queued),
                    changed(rows, index(130), signing=0),
                    changed(rows, index(131), count=1 if node == 3 else 13),
                    changed(rows, index(134), count=rows[index(133)].count),
                    changed(rows, index(134), missed=rows[index(134)].missed ^ 1),
                    changed(rows, index(135), bit=rows[index(135)].bit ^ 1),
                    changed(rows, index(139), eff=rows[index(139)].eff + 1),
                    changed(rows, index(140), count=rows[index(140)].count + 1)])
    return bad


def decode(output, row_type):
    lines = [line[5:] for line in output.splitlines() if line.startswith("ETNA ")]
    if len(lines) != 1:
        raise SystemExit("Expected one devnet observation")
    rows = json.loads(lines[0])
    if not isinstance(rows, list) or any(not isinstance(row, list) or len(row) != len(row_type._fields)
                                         for row in rows):
        raise SystemExit("Invalid devnet observation shape")
    return typed(rows, row_type)


def observations(output):
    return index([decode(output, Row)])


def restored(history, replay=REPLAY, heights=HEIGHTS):
    # Validate both histories before projecting the restored node's states.
    n = len(replay)
    if (tuple(row.height for row in history) != replay + heights
            or history[:n] != history[n:2 * n]):
        raise SystemExit("Expected identical observations before and after replay of "
                         f"{replay[0]}–{replay[-1]}")
    return history[n:]


def restored_turnover(history):
    # At 260 replay the whole first window. At 384 the next committee
    # is already queued, but 385–388 are only produced after restart.
    (_, first), (_, second) = WINDOWS
    split = 2 * len(first)
    before = second[:second.index(384) + 1]
    return (restored(history[:split], first, first) +
            restored(history[split:], before, second))


def controls(logs):
    history = logs[CHECKPOINTS]
    bad = [history[::2], history[:2] + history[3:], history[:2] + history[1:], history[:-1]]
    bad.extend(changed(history, step, app=138, comet=138, el=138) for step in (2, 3))
    for step, row in enumerate(history):
        for field, value in row._asdict().items():
            bad.append(changed(history, step, **{field: value - 1}))
    return bad


def stake_controls(logs):
    bad = []
    n = len(REPLAY)
    for history in logs.values():
        bad.extend([history[1:], history[:-1], history[:2] + history[3:],
                    history[:n] + history[n - 1:], history[:n] + history[n:][::-1],
                    tuple(row for row in history if not 131 <= row.height <= 135)])
        # The old snapshot fixture starts its generation at 123. In this
        # fixture that height is only the parent of checkpoint 124.
        bad.append(tuple(row._replace(start=123) for row in history))
        bad.append(changed(history, 0, full=124))
        for step, row in enumerate(history):
            for field, value in row._asdict().items():
                if field in ("signing", "following", "queued"):
                    other = 3 - value
                elif field == "updates":
                    # Dropping both power changes leaves just the joins and exits.
                    other = 4 if value else 6
                else:
                    other = value ^ 1
                bad.append(changed(history, step, **{field: other}))
    return bad


def turnover_controls(logs):
    bad = []
    for history in logs.values():
        # Omit or repeat the full store, or end before the last observation.
        bad.extend([history[:4] + history[5:], history[:5] + history[4:], history[:-1]])
        for step, row in enumerate(history):
            for field, value in row._asdict().items():
                if field in ("live", "stored", "signing", "following", "queued"):
                    # Swap old and new keys without changing either stake total.
                    other = 2 if value == 1 else 1
                elif field == "updates":
                    # Count entries and exits only, omitting shared power changes.
                    other = {6: 4, 5: 2, 2: 0, 0: 2}[value]
                else:
                    other = value ^ 1
                bad.append(changed(history, step, **{field: other}))
    return bad


def images(client, *, anvil="ANVIL_IMAGE"):
    # The test harness mounts local files and must use a local Docker daemon.
    host = os.environ.get("DOCKER_HOST")
    if not host or os.environ.get("DOCKER_CONTEXT"):
        host = run(["docker", "context", "inspect", "--format",
                    "{{.Endpoints.docker.Host}}"], client).strip()
    if not host.startswith("unix://"):
        raise SystemExit("The disposable devnet requires a local Docker socket")
    script = (client / "tests/entrypoint.sh").read_text()
    pins = {}
    for name in (anvil, "ALETHIA_RETH_IMAGE"):
        prefix = "export %s=${%s:-" % (name, name)
        image, = [line[len(prefix):-1] for line in script.splitlines()
                  if line.startswith(prefix) and line.endswith("}")]
        metadata, = json.loads(run(["docker", "image", "inspect", image], client))
        if name == "ALETHIA_RETH_IMAGE":
            manifest = (client / "Cargo.toml").read_text()
            revisions = set(re.findall(r'^alethia-reth-.*?rev = "([a-f0-9]{40})"', manifest, re.M))
            revision = metadata["Config"]["Labels"]["org.opencontainers.image.revision"]
            if revisions != {revision} or "@sha256:" not in image:
                raise SystemExit(f"EL image revision {revision} differs from {revisions}")
        print(name, image, metadata["Id"], flush=True)
        # Keep both fresh networks on the inspected bytes even if a tag moves.
        pins[name] = metadata["Id"]
    return pins


def build_comet(client):
    stock_consensus(client / "tools/etna-comet", "--pin-only")
    run(["bash", "script/build_comet.sh"], client, timeout=300,
        env={**os.environ, "GOWORK": "off", "GOPROXY": "off"})


def build_test(client, package, target):
    output = run(["cargo", "test", "--offline", "--locked", "-p", package, "--test",
                  target, "--no-run", "--message-format=json-render-diagnostics"],
                 client, timeout=1800)
    executable, = [event["executable"] for event in map(json.loads, output.splitlines())
                   if event.get("executable") and event["target"]["name"] == target]
    return executable


def build(client):
    build_comet(client)
    tests = client / "crates/abci/tests"
    shutil.copyfile(HERE / "devnet.rs", tests / "formal_devnet.rs")
    (tests / "formal_devnet").mkdir()
    for fixture in ("takeover.rs", "turnover.rs", "penalty.rs", "commit.rs", "handover_delay.rs",
                    "delivery.rs", "charge.rs"):
        shutil.copyfile(HERE / fixture, tests / "formal_devnet" / fixture)
    executable = build_test(client, "abci", "formal_devnet")
    for test in ("takeover::commit_requires_distinct_weighted_quorum",
                 "takeover::penalty::last_commit_uses_rpc_order",
                 "takeover::penalty::pre_outage_history",
                 "takeover::delivery::requires_stable_successor_receipt"):
        if "1 passed" not in run([executable, "--exact", test], client):
            raise SystemExit(f"Missing commit check {test}")
    return executable


def execute(command, cwd, env, interrupts, timeout=660):
    # Own the test process directly. Give the Rust harness time to finish
    # its signal cleanup before checking the label or removing its worktree.
    end = time.monotonic() + timeout
    waitid = os.waitid
    opts = os.WEXITED | os.WNOHANG | os.WNOWAIT
    with TemporaryFile(mode="w+t") as stream:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdout=stream,
                                   start_new_session=True)

        # Keep the private session leader unreaped until after the last group
        # signal. Its PID cannot be recycled into an unrelated group in between.
        def exited():
            return waitid(os.P_PID, process.pid, opts) is not None

        try:
            while not exited():
                if interrupts:
                    raise SystemExit(128 + interrupts[0])
                left = end - time.monotonic()
                if left <= 0:
                    raise SystemExit(f"Devnet test timed out after {timeout}s")
                time.sleep(min(0.1, left))
        finally:
            try:
                if not exited():
                    os.killpg(process.pid, interrupts[0] if interrupts else signal.SIGTERM)
                    deadline = time.monotonic() + 30
                    while not exited() and time.monotonic() < deadline:
                        time.sleep(0.1)
                # The harness exits after its Docker cleanup. Its external
                # app, launcher and lander may outlive it, even on an error.
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            finally:
                process.wait(timeout=10)
        stream.seek(0)
        output = stream.read()
        if process.returncode:
            raise SystemExit(f"Devnet test failed ({process.returncode})\n{output[-4000:]}")
        return output


def check_cleanup(client, owner):
    label = f"label=taiko-client-rs.test-run={owner}"
    remaining = []
    for args in (["ps", "-aq"], ["network", "ls", "-q"]):
        remaining.extend(run(["docker", *args, "--filter", label], client, timeout=30).split())
    if remaining:
        raise SystemExit(f"Devnet resources remain for {label}: {remaining}")


def run_case(client, executable, pins, test, variable, schedule=None, *, package="crates/abci"):
    owner = "formal-" + uuid4().hex
    env = {**os.environ, **pins, "TAIKO_CLIENT_RS_TEST_RUN": owner}
    # A native case must choose its own schedule. Keep executable and
    # image pins, but never inherit this or a sibling fixture's input.
    for name in (variable, "ETNA_CHECKPOINTS", "ETNA_STAKE_STEPS", "ETNA_EXIT_HEIGHT",
                 "ETNA_MISS_STOP", "ETNA_OFFLINE_NODE", "ETNA_HANDOVER", "ETNA_DELIVERY",
                 "ETNA_REJOIN", "ETNA_JOIN", "ETNA_CUTOVER", "ETNA_INTERRUPTED", "ETNA_RETIRED",
                 "ETNA_SERVICE_INPUTS", "ETNA_NATIVE_INPUTS", "ETNA_HOST_INPUTS", "ETNA_TRUST_INPUTS",
                 "ETNA_BLOCK_INPUTS", "ETNA_PENDING_INPUTS", "ETNA_CHARGE_INPUTS", "ETNA_REFERENCE_INPUTS",
                 "ETNA_SWITCH_INPUTS", "ETNA_ROLLOUT", "ETNA_OVERLAP", "ETNA_SNAPSHOT_INPUTS", "ETNA_REMOTE_INPUTS",
                 "ETNA_THREE_INPUTS", "ETNA_RESUBMIT_INPUTS", "ETNA_LANDER_REORG_INPUTS",
                 "ETNA_ENGINE_INPUTS", "ETNA_JOINT_INPUTS"):
        env.pop(name, None)
    if schedule is not None:
        env[variable] = json.dumps(schedule)
    print(f"Starting {owner} {test} with {'native' if schedule is None else 'TLC'} inputs", flush=True)
    interrupts = []
    handlers = {sig: signal.signal(sig, lambda signum, _: interrupts.append(signum))
                for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        try:
            output = execute([executable, "--exact", test, "--ignored", "--nocapture"],
                             client / package, env, interrupts)
        finally:
            check_cleanup(client, owner)
    finally:
        for sig, handler in handlers.items():
            signal.signal(sig, handler)
    if interrupts:
        raise SystemExit(128 + interrupts[0])
    return output


def observe(client, executable, pins, checkpoints=None):
    return observations(run_case(client, executable, pins, "checkpoint_release",
                                 "ETNA_CHECKPOINTS", checkpoints))


def observe_stake(client, executable, pins, steps=None):
    tests = ("native_exit", "native_return") if steps is None else ("committee_switch",)
    logs = []
    for test in tests:
        output = run_case(client, executable, pins, f"takeover::{test}", "ETNA_STAKE_STEPS", steps)
        history = decode(output, Stake)
        logs.append(restored(history) if steps is None else history)
    return stake_index(logs, STEPS if steps is None else {steps})


def observe_turnover(client, executable, pins, exit_at=None):
    tests = ("early", "at_store", "late") if exit_at is None else ("driven",)
    logs = []
    for test in tests:
        output = run_case(client, executable, pins, f"takeover::turnover::{test}",
                          "ETNA_EXIT_HEIGHT", exit_at)
        history = decode(output, Turnover)
        logs.append(restored_turnover(history) if exit_at is None else history)
    return turnover_index(logs, EXITS if exit_at is None else {exit_at})


def observe_penalty(client, executable, pins, stop=None):
    tests = STOPS if stop is None else {stop: "driven"}
    logs = {}
    for expected, test in tests.items():
        output = run_case(client, executable, pins, f"takeover::penalty::{test}",
                          "ETNA_MISS_STOP", stop)
        logs.update(penalty_index([decode(output, Penalty)], {expected}))
    return logs


def observe_eligibility(client, executable, pins, node=None):
    tests = OFFLINE if node is None else {node: "eligible_driven"}
    logs = {}
    for expected, test in tests.items():
        output = run_case(client, executable, pins, f"takeover::penalty::{test}",
                          "ETNA_OFFLINE_NODE", node)
        logs.update(eligibility_index([decode(output, Eligibility)], {expected}))
    return logs


def sources(module):
    paths = [*HERE.parent.glob("*.tla"), HERE / f"{module}.tla", HERE / f"{module}.cfg",
             HERE / "devnet.rs", HERE / "takeover.rs", HERE / "turnover.rs", HERE / "penalty.rs",
             HERE / "commit.rs", HERE / "handover_delay.rs", HERE / "delivery.rs",
             HERE / "charge.rs"]
    return {path: path.read_bytes() for path in paths}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local client git revision")
    parser.add_argument("--traces", action="store_true")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--committee", action="store_true",
                      help="check six nodes and two orders of anchored staking thresholds")
    mode.add_argument("--turnover", action="store_true",
                      help="check exit and seat reuse across full stores at 256 and 384")
    mode.add_argument("--penalty", action="store_true",
                      help="check missed votes, automatic release and the reweighted return")
    mode.add_argument("--eligibility", action="store_true",
                      help="compare two seated keys as signing passes from fallback to candidates")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna devnet at {revision}", flush=True)
    jar = args.jar.resolve(strict=True)
    module = ("PenaltyTrace" if args.penalty or args.eligibility else
              "TakeoverTrace" if args.committee or args.turnover else MODULE)
    start = sources(module)
    if args.eligibility:
        replay = observe_eligibility
        model = eligibility_model(tlc(jar, "MissEligibility", module=module,
                                      row_type=Eligibility))
        print(f"MissEligibility TLC exported {sum(map(len, model.values()))} histories", flush=True)
    elif args.penalty:
        replay = observe_penalty
        model = penalty_model(jar, module)
    elif args.turnover:
        replay = observe_turnover
        model = turnover_model(jar, module)
    elif args.committee:
        replay = observe_stake
        model = stake_index(tlc(jar, "StakeSwitch", module=module, row_type=Stake), STEPS)
    else:
        replay = observe
        model = index(tlc(jar, SCENARIO, module=module, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client)
        executable = build(client)
        driven = {}
        for inputs in sorted(model):
            driven.update(replay(client, executable, pins, inputs))
        native = replay(client, executable, pins)
    if sources(module) != start:
        raise SystemExit("Model or devnet inputs changed during the run")
    if args.eligibility:
        compare(jar, "MissEligibility", module, Eligibility, select_eligibility(model, driven),
                driven, native,
                eligibility_controls, args.traces)
    elif args.penalty:
        first = [release_prefix(group) for group in (model, driven, native)]
        compare(jar, "MissRelease", module, Penalty, *first, penalty_controls, args.traces)
        compare(jar, "MissReturn", module, Penalty, model, driven, native, penalty_controls, args.traces)
    elif args.turnover:
        compare_turnover(jar, module, model, driven, native, args.traces)
    elif args.committee:
        compare(jar, "StakeSwitch", module, Stake, model, driven, native, stake_controls, args.traces)
    else:
        compare(jar, SCENARIO, module, Row, model, driven, native, controls, args.traces)


if __name__ == "__main__":
    main()
