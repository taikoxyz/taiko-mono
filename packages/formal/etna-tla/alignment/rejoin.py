"""Compare governance recovery, WAL replay and peer catch-up on isolated local devnets."""

import argparse
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, decode, images, run_case
from restart import compare

PENDING_SOURCES = (HERE / "testdata/pending_vote.go", HERE / "testdata/pending_vote_test.go")
MODULE = "RejoinTrace"
SCENARIO = "RecoveryRejoin"
Row = namedtuple("Row", "mode event generation local comet key vote settled floor ready "
                        "l1_generation nonce start app_exit launcher_stop")
MODES = {1: "native_first", 2: "native_later", 3: "rebuilt_first", 4: "rebuilt_later",
         5: "second_first", 6: "second_later", 7: "invalidate_first", 8: "invalidate_later"}


def check_steps(rows):
    if not rows or rows[0].mode not in MODES or len({r.mode for r in rows}) != 1:
        raise SystemExit("Unknown or mixed recovery schedules")
    mode = rows[0].mode
    prefix = (1, 2) if mode == 4 else (1,)
    if mode in (5, 6, 7, 8):
        prefix = (1, 8, 9, 10, 1) if mode in (7, 8) else (1, 8, 10, 1)
    events = prefix + (3, 4, 5, 6, 7)
    if tuple(r.event for r in rows) != events:
        raise SystemExit("Missing, duplicated or reordered rejoin steps")


def project(rows):
    """Check actual height relationships before collapsing unobserved blocks."""
    check_steps(rows)
    saved, opened, decision, away, back, landed = rows[0], *rows[-5:]
    cut, tip = saved.settled, saved.local
    later = saved.mode in (2, 4, 6, 8)
    distance = 1 if saved.mode in (3, 4) else 2
    if (not cut or (tip < cut + 4 if later else tip != cut)
            or opened.local != tip or decision.local != tip + distance
            or away.local < decision.local + 2 or away.comet != away.local + 2
            or back.local < away.comet + 3 or landed.settled < back.local
            or min(landed.local, landed.comet) < landed.settled):
        raise SystemExit(f"Inconsistent recovery heights: {rows}")
    prefix = 5 if later else 1
    confirmed = prefix + distance
    ranks = {0: 0, cut: 1, tip: prefix, decision.local: confirmed,
             away.local: confirmed + 2, away.comet: confirmed + 4, back.local: confirmed + 7}

    def floor(h):
        if h == 0:
            return 0
        if not later or h != tip - 2:
            raise SystemExit(f"Unexpected execution floor {h} in {rows}")
        return prefix - 2

    def height(h, final):
        # Only the last sample permits extra progress during landing and L1 finality.
        if final and h >= back.local:
            return ranks[back.local]
        if h not in ranks:
            raise SystemExit(f"Unmatched height {h} in {rows}")
        return ranks[h]

    return tuple(r._replace(local=height(r.local, r.event == 7),
                            comet=height(r.comet, r.event == 7),
                            settled=height(r.settled, r.event == 7),
                            floor=floor(r.floor), start=height(r.start, False)) for r in rows)


def index(histories):
    logs = {}
    for rows in histories:
        check_steps(rows)
        if rows[0].mode in logs:
            raise SystemExit("Duplicated rejoin schedule")
        logs[rows[0].mode] = rows
    if logs.keys() != MODES.keys():
        raise SystemExit("Expected both pending heights for each recovery path")
    return logs


def shutdown_paths(histories, indexer=index, event=10):
    """Require both logged shutdown routes, identical in every other field."""
    groups = {1: [], 2: []}
    for rows in histories:
        tags = [r.launcher_stop for r in rows if r.event == event]
        if len(tags) > 1 or (tags and tags[0] not in groups):
            raise SystemExit("Invalid launcher shutdown")
        # A first-generation rejoin without supersession has no stop.
        for tag in tags or groups.keys():
            groups[tag].append(rows)
    paths = {tag: indexer(rows) for tag, rows in groups.items()}
    for key, original in paths[1].items():
        alternate = tuple(r._replace(launcher_stop=2) if r.event == event else r
                          for r in original)
        if alternate != paths[2][key]:
            raise SystemExit(f"Shutdown changed other observations at {key}")
    return paths


def select_shutdown(paths, actual):
    # Order of the process callbacks is an observation, never a client input.
    if actual.keys() != paths[1].keys():
        raise SystemExit("Incomplete recovery observations")
    selected = {}
    for key, rows in actual.items():
        tags = tuple(r.launcher_stop for r in rows)
        choices = [p[key] for p in paths.values() if tuple(r.launcher_stop for r in p[key]) == tags]
        if not choices:
            raise SystemExit(f"Unmatched launcher stop at {key}")
        selected[key] = choices[0]
    return selected


def altered(field, value):
    # Either evidenced stop is legal. Zero at the stop is checked separately.
    return 3 if field == "launcher_stop" and value else value + 1


def controls(logs):
    bad = []
    for history in logs.values():
        for i, row in enumerate(history):
            bad.append(history[:i] + history[i+1:])
            for field, value in row._asdict().items():
                bad.append(changed(history, i, **{field: altered(field, value)}))
        opened = history[-5]
        bad.extend([changed(history, -5, vote=1 - opened.vote, key=1 - opened.key),
                    changed(history, -4, vote=2 - history[-4].vote), changed(history, -3, vote=2),
                    changed(history, -2, vote=0), changed(history, -1, settled=1)])
        bad.extend([changed(history, -5, ready=0), changed(history, -2, ready=0)])
        if opened.key:
            bad.extend([changed(history, -5, vote=0), changed(history, -5, key=0)])
        if opened.mode == 4:
            bad.extend([changed(history, -5, settled=history[0].settled),
                        changed(history, 1, settled=opened.settled),
                        changed(history, -2, floor=0), changed(history, -1, floor=0)])
        if opened.mode >= 5:
            bad.extend([changed(history, -6, generation=1), changed(history, -6, nonce=1),
                        changed(history, -5, generation=1), changed(history, -1, nonce=1),
                        changed(history, -7, app_exit=0), changed(history, -7, launcher_stop=0),
                        changed(history, -7, l1_generation=1), changed(history, -8, key=0),
                        changed(history, -8, ready=0)])
            if opened.mode in (6, 8):
                bad.extend([changed(history, -6, comet=history[0].comet),
                            changed(history, -6, start=history[0].settled),
                            changed(history, 1, settled=history[0].settled)])
            if opened.mode in (7, 8):
                bad.extend([changed(history, 2, nonce=1), changed(history, -6, nonce=2)])
    return bad


def build(client, *, cutover=False):
    build_comet(client)
    launcher = client / "tools/etna-comet"
    decoder = launcher / "cmd/formal-pending"
    decoder.mkdir(parents=True)
    for source in PENDING_SOURCES:
        shutil.copyfile(source, decoder / source.name)
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off"}
    run(["go", "test", "-mod=readonly", "-buildvcs=false", "-count=1", "."], decoder, env=env)
    run(["go", "build", "-mod=readonly", "-buildvcs=false", "-o",
         client / "target/formal-pending", "."],
        decoder, env=env)
    tests = client / "bin/client/tests"
    shutil.copyfile(HERE / "rejoin.rs", tests / "formal_rejoin.rs")
    shutil.copyfile(HERE / "commit.rs", tests / "support/formal_commit.rs")
    for name in ("rejoin_vote.rs", "rejoin_record.rs", "rejoin_generation.rs", "rejoin_prefix.rs",
                 "validator_store.rs", "rejoin_wait.rs"):
        shutil.copyfile(HERE / name, tests / "support" / name)
    recovery = tests / "support/recovery"
    shutil.copyfile(HERE / "rejoin_exit.rs", recovery / "rejoin_exit.rs")
    # The test harness keeps child handles and the recovered peer in separate modules.
    with (tests / "support/process.rs").open("a") as module:
        module.write('\n#[path = "rejoin_wait.rs"]\nmod rejoin_wait;\n')
    with (recovery / "mod.rs").open("a") as module:
        module.write('\nmod rejoin_exit;\n')
    if cutover:
        (tests / "formal_rejoin").mkdir()
        shutil.copyfile(HERE / "cutover.rs", tests / "formal_rejoin/cutover.rs")
        shutil.copyfile(HERE / "retired.rs", tests / "formal_rejoin/retired.rs")
        shutil.copyfile(HERE / "interrupted.rs", tests / "formal_rejoin/interrupted.rs")
        shutil.copyfile(HERE / "signer_progress.rs", tests / "formal_rejoin/signer_progress.rs")
        with (tests / "formal_rejoin.rs").open("a") as module:
            module.write('\n#[path = "formal_rejoin/cutover.rs"]\nmod cutover;\n')
            module.write('\n#[path = "formal_rejoin/signer_progress.rs"]\nmod signer_progress;\n')
    executable = build_test(client, "taiko-client", "formal_rejoin")
    checks = ["support::rejoin_vote::stopped_signer_keeps_history_and_owner",
              "support::recovery::rejoin_exit::requires_expected_exit_and_reason"]
    if cutover:
        checks.append("signer_progress::retains_signing_position")
    for test in checks:
        if "1 passed" not in run([executable, "--exact", test], client):
            raise SystemExit(f"Missing recovery fixture check {test}")
    return executable


def observe(client, executable, pins, model=None, traces=False):
    logs = []
    for mode in (MODES if model is None else sorted(model)):
        test, schedule = MODES[mode], None
        if model is not None:
            first = model[mode][0]
            test = "from_model"
            events = {row.event for row in model[mode]}
            action = ("invalidate" if 9 in events else "recover" if 8 in events else
                      "retain" if model[mode][-5].key else "rebuild")
            schedule = (first.local - first.settled, action)
        output = run_case(client, executable, pins, test, "ETNA_REJOIN", schedule,
                          package="bin/client")
        rows = decode(output, Row)
        if not rows or rows[0].mode != mode:
            raise SystemExit(f"Unexpected recovery schedule for {test}")
        if traces:
            print(test, "raw", *Row._fields, flush=True)
            for row in rows:
                print(" ", *row, flush=True)
        logs.append(project(rows))
    return index(logs)


def sources():
    paths = [*HERE.parent.glob("*.tla"), *HERE.glob(f"{MODULE}.*"), HERE / "rejoin.rs",
             HERE / "rejoin_vote.rs", HERE / "rejoin_record.rs", HERE / "rejoin_generation.rs",
             HERE / "ShutdownSample.tla", HERE / "rejoin_exit.rs", HERE / "rejoin_prefix.rs", HERE / "rejoin_wait.rs",
             HERE / "validator_store.rs", HERE / "commit.rs", *PENDING_SOURCES,
             HERE / "rejoin.py", HERE / "client.py",
             HERE / "devnet.py", HERE / "check.py", HERE / "restart.py"]
    return {path: path.read_bytes() for path in paths}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local client and contract revision")
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna recovery devnet at {revision}", flush=True)
    jar = args.jar.resolve(strict=True)
    start = sources()
    paths = shutdown_paths(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    model = paths[1]
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client)
        driven = observe(client, executable, pins, model, args.traces)
        native = observe(client, executable, pins, traces=args.traces)
    if sources() != start:
        raise SystemExit("Model or rejoin inputs changed during the run")
    model = select_shutdown(paths, driven)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="recovery devnet")


if __name__ == "__main__":
    main()
