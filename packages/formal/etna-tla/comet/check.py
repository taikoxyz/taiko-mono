"""Build stock consensus tests or check WAL replay and compare bootstrap with #6227."""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
from contextlib import contextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

MODULE = "github.com/cometbft/cometbft@v0.40.1"
# Same module checksum as the Etna signer's go.sum.
CHECKSUM = "h1:mYA1p9Ud0nkh3cMdC9z+ruiGkpEB+dSjIZ/jegMnsz4="
OVERLAYS = Path(__file__).resolve().parent / "testdata"
TEST = "TestEtnaCheckpointPrevote"
WAL_TEST = "TestEtnaWAL"
PROPOSERS = {1: "stock", 2: "6227"}


def apply_6227(store):
    """Apply only cometbft/cometbft#6227's LoadValidators hunk to the disposable copy."""
    original = b"\t\tvs.IncrementProposerPriority(cmtmath.SafeConvertInt32(height - lastStoredHeight)) // mutate"
    replacement = b"""\t\t// Replay one increment per height, as updateState does on the live
\t\t// chain, so that rescaling and centering of priorities happen at every
\t\t// step rather than only once before all increments.
\t\tfor h := lastStoredHeight; h < height; h++ {
\t\t\tvs.IncrementProposerPriority(1) // mutate
\t\t}"""
    source = store.read_bytes()
    if hashlib.sha256(source).hexdigest() != "32aa1743ae14e624569c9c20824a3a476330d4d00cf899a3b76d3c6f8605c63e":
        raise SystemExit("Unexpected v0.40.1 state/store.go")
    patched = source.replace(original, replacement)
    if hashlib.sha256(patched).hexdigest() != "d07a2ac7d0cbe294973062be99fe10c9b8a00208a7aef81dedd185e6cc3aec70":
        raise SystemExit("Unexpected #6227 state/store.go")
    store.write_bytes(patched)


def check(tree, env, mode, *, wal_only=False, proposer_only=False):
    tests = [WAL_TEST] if mode == "stock" and not proposer_only else []
    if not wal_only:
        tests.append(TEST)
    run = subprocess.run(
        ["go", "test", "-json", "-mod=readonly", "-buildvcs=false", "./consensus",
         "-run", f"^({'|'.join(tests)})$", "-count=1", "-timeout=90s"],
        stdout=subprocess.PIPE, text=True, cwd=tree, timeout=300,
        env={**env, "ETNA_LOAD_VALIDATORS": mode},
    )
    passed = set()
    histories = {}
    for line in run.stdout.splitlines():
        event = json.loads(line)
        output = event.get("Output", "")
        if output.startswith("ETNA "):
            name = event["Test"]
            if name in histories:
                raise SystemExit(f"Duplicate history for {name}")
            histories[name] = json.loads(output.removeprefix("ETNA "))
        if run.returncode:
            print(output, end="", file=sys.stderr)
        elif not (wal_only or proposer_only) and output.lstrip().startswith(("etna_", "--- PASS:", "ok")):
            print(output, end="")
        if event["Action"] == "pass" and "Test" in event:
            passed.add(event["Test"])
    run.check_returncode()
    # go test exits successfully when no tests matched or a subtest skipped.
    expected = set(tests)
    wal_cases = [f"{WAL_TEST}/retained", f"{WAL_TEST}/missing"] if WAL_TEST in tests else []
    expected.update(wal_cases)
    if TEST in tests:
        for checkpoint in (130, 136):
            case = f"{TEST}/{mode}_{checkpoint}"
            expected.update({case, f"{case}/vote_141", f"{case}/vote_142"})
    if expected - passed:
        raise SystemExit(f"Missing passing tests: {sorted(expected - passed)}")
    vote = f"{TEST}/{mode}_136/vote_142"
    if histories.keys() != set(wal_cases) | ({vote} if TEST in tests else set()):
        raise SystemExit(f"Unexpected consensus histories: {sorted(histories)}")
    for mode_id, name in enumerate(wal_cases, 1):
        if not histories[name] or any(row[0] != mode_id for row in histories[name]):
            raise SystemExit(f"Wrong WAL mode for {name}")
    if TEST in tests:
        rows = histories[vote]
        if (not isinstance(rows, list) or
                any(not isinstance(row, list) or len(row) != 8 or
                    any(type(field) is not int for field in row) or
                    PROPOSERS.get(row[0]) != mode or row[2] != 142 or
                    any(bit not in (0, 1) for bit in row[3:]) for row in rows) or
                [row[1] for row in rows] not in ([1, 3], [1, 2, 3])):
            raise SystemExit(f"Malformed proposer history for {vote}")
        if proposer_only:
            return rows
    return [histories[name] for name in wal_cases]


@contextmanager
def stock_tree():
    env = {**os.environ, "GOWORK": "off"}
    with TemporaryDirectory() as temp:
        info = json.loads(subprocess.check_output(
            ["go", "mod", "download", "-json", MODULE], cwd=temp, env=env, timeout=120,
        ))
        if info["Sum"] != CHECKSUM:
            raise SystemExit("Unexpected CometBFT module checksum")
        with ZipFile(info["Zip"]) as source:
            source.extractall(temp)
        yield Path(temp, MODULE), env


def build_test(dest, *names):
    with stock_tree() as (tree, env):
        for name in names:
            shutil.copyfile(OVERLAYS / name, tree / "consensus" / f"etna_{name}")
        subprocess.run(
            ["go", "test", "-c", "-mod=readonly", "-buildvcs=false",
             "-o", str(dest.resolve()), "./consensus"],
            cwd=tree, env=env, timeout=300, check=True,
        )


@contextmanager
def consensus_tree():
    with stock_tree() as (tree, env):
        for name in ("prevote_test.go", "restore_test.go", "wal_test.go"):
            shutil.copyfile(OVERLAYS / name, tree / "consensus" / f"etna_{name}")
        yield tree, env


def proposer_history(source):
    # Each selection starts at the verified stock zip, including after a patched run.
    with consensus_tree() as (tree, env):
        if source == 2:
            apply_6227(tree / "state" / "store.go")
        return check(tree, env, PROPOSERS[source], proposer_only=True)


def run(*, wal_only=False):
    with consensus_tree() as (tree, env):
        if wal_only:
            return check(tree, env, "stock", wal_only=True)
        check(tree, env, "stock")
        apply_6227(tree / "state" / "store.go")
        check(tree, env, "6227")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--pin-only", action="store_true", help="print the expected stock module and checksum")
    mode.add_argument("--wal-only", action="store_true", help="export stock WAL observations as JSON")
    mode.add_argument("--proposer-only", type=int, nargs="*", choices=PROPOSERS,
                      help="export joining prevotes for stock (1) and/or #6227 (2) in source order")
    mode.add_argument("--build-ballot", type=Path, help="build the stock consensus ballot test here")
    mode.add_argument("--build-wait", type=Path, help="build the stock consensus wait test here")
    mode.add_argument("--build-wire", type=Path, help="build the live ABCI wait comparison here")
    args = parser.parse_args()
    if args.pin_only or args.build_ballot or args.build_wait or args.build_wire:
        if args.build_ballot:
            build_test(args.build_ballot, "ballot_test.go")
        elif args.build_wait:
            build_test(args.build_wait, "wait_test.go", "drain_test.go", "late_test.go")
        elif args.build_wire:
            build_test(args.build_wire, "ballot_test.go", "wait_wire_test.go",
                       "wait_test.go", "late_test.go", "late_wire_test.go", "successor_test.go",
                       "catchup_test.go", "limit_test.go", "progress_test.go", "progress_rpc_test.go",
                       "progress_replay_test.go", "progress_cold_test.go", "recovery_quorum_test.go",
                       "recovery_rounds_test.go", "recovery_fresh_test.go",
                       "recovery_confirm_test.go", "recovery_rollover_test.go", "recovery_finality_test.go",
                       "recovery_store_test.go")
        print(json.dumps({"module": MODULE, "sum": CHECKSUM}))
    elif args.wal_only:
        print(json.dumps({"module": MODULE, "sum": CHECKSUM, "histories": run(wal_only=True)}))
    elif args.proposer_only is not None:
        sources = args.proposer_only or list(PROPOSERS)
        if len(sources) != len(set(sources)):
            parser.error("duplicate proposer source")
        print(json.dumps({"module": MODULE, "sum": CHECKSUM,
                          "histories": [proposer_history(source) for source in sources]}))
    else:
        run()
