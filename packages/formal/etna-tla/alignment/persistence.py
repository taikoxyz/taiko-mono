"""Compare cold disk restarts against the Etna launcher's stock CometBFT."""

import argparse
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import promotion
from check import HERE, REVISION, ROOT, changed, require_temporal, run, tlc, trace_run
from restart import compare, stock_consensus, typed
from wait import index as by_input

MODULE = "PersistenceTrace"
SCENARIO = "Persistence"
INITIAL = "InitialPersistence"
Row = namedtuple("Row", "initial target cut event app block state response "
                        "result replayed finalized commits init")
DRIVEN = {(a, b, cut) for a, b in [(1, 1), (7, 7), (7, 8)] for cut in range(1, 6)}
NATIVE = DRIVEN | {(a, b, cut) for a, b in [(2, 2), (1001, 1001), (1001, 1002)]
                   for cut in range(1, 6)}


def index(histories, expected=DRIVEN):
    logs = by_input(histories, expected, inputs=lambda row: row[:3])
    for key, rows in logs.items():
        if tuple(row.event for row in rows) != (*range(1, key[2] + 1), 6, 7, 8):
            raise SystemExit(f"Incomplete or reordered persistence history for {key}")
    return logs


def incomplete(logs):
    """Apply the stronger recovery goal independently of stock behavior."""
    failed = set()
    for key, rows in logs.items():
        before, first, again = rows[-3:]
        if (any(r.result != 1 or not r.app == r.state == r.block == before.block
                for r in (first, again)) or again.replayed or again.finalized or again.commits):
            failed.add(key)
    return failed


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            for name in Row._fields[4:]:
                yield changed(rows, i, **{name: getattr(row, name) ^ 1})
        # A coherent alternative for the first-block interruption. It would
        # recover with a live app before Commit or the saved result after it.
        first, again = rows[-2:]
        if first.result == 2:
            live = int(first.app != first.block)
            recovered = first._replace(app=first.block, state=first.block, response=1,
                                       result=1, replayed=1, finalized=live, commits=live)
            yield (*rows[:-2], recovered, again._replace(app=first.block, state=first.block,
                                                        response=1, result=1, init=0))
        elif first.initial == first.target > 1 and first.cut in (2, 3, 4):
            before = rows[-3]
            failed = before._replace(event=7, result=2, init=int(before.app == 0))
            yield (*rows[:-2], failed, failed._replace(event=8))


# Pin only the reviewed consensus/replay.go hunks and the resulting v0.40.1 file.
# Neither experimental build is a candidate release or a new client pin.
PATCHES = {
    "4209215c81e5f0e8e5f24c8ed82adec7ed2a46b432898dfc0d69127e4fcf9063":
        (6174, "13680d0eb85d81c1c54057f5a1ba4b0cdf36f942979c7e622cc611d0ebcd3b77"),
    "00a01334e2400dd7044c8b6d1dd560ff0315c2800e84a32e04010adffa161408":
        (6239, "d1fa49bb0f0b310e1749d2dace1feccee341d2bcedb435e831981981bf0259f1"),
}


def reviewed_patch(path):
    raw = path.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    if digest not in PATCHES:
        raise SystemExit(f"Unrecognized replay patch {digest}")
    number, expected = PATCHES[digest]
    return number, expected, raw.decode()


def engine_copy(work, env, stock):
    info = json.loads(run(["go", "mod", "download", "-json", stock["module"]], work, env=env))
    if info["Sum"] != stock["sum"]:
        raise SystemExit("Unexpected CometBFT archive checksum")
    root = work / "engine"
    root.mkdir()
    with ZipFile(info["Zip"]) as source:
        source.extractall(root)
    tree = root / stock["module"]
    # Only the copy of the launcher's module in the temporary directory changes.
    run(["go", "mod", "edit", f"-replace={info['Path']}={tree}"], work, env=env)
    return tree


def apply_replay(work, env, stock, patch):
    number, expected, hunks = patch
    tree = engine_copy(work, env, stock)
    header = "--- a/consensus/replay.go\n+++ b/consensus/replay.go\n"
    run(["git", "apply", "--no-index", "-"], tree, input=header + hunks)
    if hashlib.sha256((tree / "consensus/replay.go").read_bytes()).hexdigest() != expected:
        raise SystemExit("Unexpected replay.go after applying the patch")
    print(f"Experimental v0.40.1 with CometBFT #{number} replay.go only", flush=True)


def stage_fixtures(work, names=("persistence_test.go", "promotion_test.go", "launch_test.go")):
    for name in names:
        if os.path.lexists(work / name):
            raise SystemExit(f"Launcher already provides {name}")
    for name in names:
        shutil.copyfile(HERE / "testdata" / name, work / name)


def launcher_tree(work, revision):
    archive = subprocess.check_output(
        ["git", "archive", "--format=zip", f"{revision}:packages/taiko-client-rs/tools/etna-comet"],
        cwd=ROOT, timeout=90,
    )
    with ZipFile(io.BytesIO(archive)) as files:
        files.extractall(work)
    return stock_consensus(work, "--pin-only")


def stage(work, revision, env, patch):
    stock = launcher_tree(work, revision)
    if patch:
        apply_replay(work, env, stock, patch)
    stage_fixtures(work)
    run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false", "-o", "disk.test", "."],
        work, env=env, timeout=300)


def recovery_goal(jar, scenario, module, terminal):
    """Run the stronger temporal property with no observed histories as inputs."""
    with trace_run(jar, scenario, module, None) as (root, command):
        config = root / f"{module}.cfg"
        config.write_text(config.read_text() + "\nPROPERTY SuccessfulRecovery\n")
        result = subprocess.run(command, cwd=root, text=True, timeout=180,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    output = result.stdout
    require_temporal(module, output)
    if result.returncode == 0 and "Model checking completed. No error has been found." in output:
        return True
    states = re.split(r"^State \d+: ", output, flags=re.MULTILINE)
    if (result.returncode == 13 and "Error: Temporal properties were violated." in states[0]
            and len(states) >= 3 and states[-1].startswith("Stuttering\n") and terminal in states[-2]):
        return False
    raise SystemExit(f"Unexpected {module} recovery check ({result.returncode})\n{output[-1500:]}")


def verify(jar, revision, traces, strict, patch=None):
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off", "RUN_ETNA_COMET": ""}
    disk_scenario = INITIAL if patch else SCENARIO
    gate_scenario = promotion.INITIAL if patch else promotion.SCENARIO
    with TemporaryDirectory() as temp:
        work = Path(temp)
        stage(work, revision, env, patch)

        def observe(scenario, row_type, schedules=None):
            cases = "" if schedules is None else json.dumps(sorted(schedules))
            output = run(["./disk.test", "-test.v", f"-test.run=^TestEtna{scenario}$",
                          "-test.timeout=120s"], work, timeout=135,
                         env={**env, f"ETNA_{scenario.upper()}": cases})
            return [typed(json.loads(line[5:]), row_type) for line in output.splitlines()
                    if line.startswith("ETNA ")]

        # Run the independent schedules before reading any TLC output.
        independent = index(observe(SCENARIO, Row), NATIVE)
        native = promotion.index(observe(promotion.SCENARIO, promotion.Row), promotion.NATIVE)
        model = index(tlc(jar, disk_scenario, module=MODULE, row_type=Row))
        driven = index(observe(SCENARIO, Row, model.keys()))
        requests = promotion.index(tlc(jar, gate_scenario, module=promotion.MODULE,
                                       row_type=promotion.Row))
        actual = promotion.index(observe(promotion.SCENARIO, promotion.Row, requests.keys()))
    compare(jar, disk_scenario, MODULE, Row, model, driven, independent, controls, traces,
            peer="CometBFT disk", control_batch=180, control_key=lambda rows: rows[0][:3])
    compare(jar, gate_scenario, promotion.MODULE, promotion.Row, requests, actual,
            native, promotion.controls, traces, peer="Etna gate + CometBFT",
            control_batch=120, control_key=lambda rows: rows[0][:4])
    failed = incomplete(independent)
    blocked = {key for key, rows in native.items() if rows[-1].result != 1}
    print(f"Recovery incomplete for {len(failed)}/{len(independent)} native inputs "
          f"(initial, target, cut) {sorted(failed)}", flush=True)
    print(f"Promotion blocked for {len(blocked)}/{len(native)} native inputs "
          f"(initial, target, poll, cut) {sorted(blocked)}", flush=True)
    if strict:
        disk_ok = recovery_goal(jar, disk_scenario, MODULE, r"/\ event = 8")
        gate_ok = recovery_goal(jar, gate_scenario, promotion.MODULE, 'stage |-> "blocked"')
        print(f"TLC SuccessfulRecovery disk={disk_ok} promotion={gate_ok}", flush=True)
        if (disk_ok != (not incomplete(driven))
                or gate_ok != all(rows[-1].result == 1 for rows in actual.values())):
            raise SystemExit("TLC and the implementation disagree on recovery")
        if failed or blocked or not disk_ok or not gate_ok:
            raise SystemExit("The handshaker did not recover every saved block (#22547)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Etna launcher revision")
    parser.add_argument("--traces", action="store_true")
    parser.add_argument("--require-recovery", action="store_true",
                        help="also require both cold restarts to converge for every input")
    parser.add_argument("--replay-patch", type=Path,
                        help="test only the reviewed replay.go hunk from #6174 or #6239")
    args = parser.parse_args()
    patch = reviewed_patch(args.replay_patch) if args.replay_patch else None
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"CometBFT disk restart with Etna dependencies at {revision}", flush=True)
    verify(args.jar.resolve(strict=True), revision, args.traces, args.require_recovery, patch)


if __name__ == "__main__":
    main()
