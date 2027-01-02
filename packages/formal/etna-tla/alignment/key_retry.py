"""Check FilePV retries across one restart against a local KMS test server."""

import argparse
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import restart
from check import HERE, ROOT, changed, run, tlc
from persistence import engine_copy, launcher_tree, stage_fixtures
from restart import compare, typed
from wait import index as by_input

# The default Etna comparison revision predates the service backend.
SIGNER_REVISION = "75399e2f88626cb248be8578d398bf4ff55af07c"
SCENARIO = "SignerRestart"
MODULE = "KeyRetryTrace"
Row = namedtuple("Row", "site refusals cut event saved calls reply")
DRIVEN = {(0, 0, 0), (1, 1, 0), (1, 1, 1), (2, 1, 0), (2, 1, 1), (2, 2, 1), (3, 1, 0)}
NATIVE = {(0, 0, 0)} | {(site, n, cut) for site in (1, 2, 3) for n in (1, 2)
                       for cut in range(1 if site == 3 else n + 1)}


def index(histories, expected=DRIVEN):
    logs = by_input(histories, expected, inputs=lambda row: row[:3])
    for (site, n, cut), rows in logs.items():
        if cut:
            events = (1,) + (2,) * cut + (4, 5) + (2,) * (n - cut) + (3,)
        elif site == 3:
            events = (1, 3, 4) + (2,) * n + (5,)
        else:
            events = (1,) + (2,) * n + (3, 4, 5)
        if tuple(row.event for row in rows) != events:
            raise SystemExit(f"Incomplete or reordered signing history for {(site, n, cut)}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            yield changed(rows, i, saved=3 - row.saved)
            yield changed(rows, i, calls=row.calls + 1)
            yield changed(rows, i, reply=1 - row.reply)
        if rows[-1].event == 5:
            # A saved block signature might appear to avoid the service
            # entirely. Drop even the refusals on the repeated extension.
            reopened = next(i for i, row in enumerate(rows) if row.event == 4)
            yield rows[:reopened + 1] + (rows[-1]._replace(calls=rows[reopened].calls),)


def verify(jar, revision, traces):
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off", "RUN_ETNA_COMET": ""}
    with TemporaryDirectory() as temp:
        work = Path(temp)
        launcher_tree(work, revision)
        if not (work / "kms_test.go").is_file():
            raise SystemExit(f"Launcher at {revision} has no local KMS fixture")
        stage_fixtures(work, ("key_retry_test.go",))
        run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false", "-o", "retry.test", "."],
            work, env=env, timeout=300)

        def observe(inputs=None):
            cases = "" if inputs is None else json.dumps(sorted(inputs))
            output = run(["./retry.test", "-test.v", "-test.run=^TestEtnaKeyRetry$",
                          "-test.timeout=120s"], work, timeout=135,
                         env={**env, "ETNA_KEY_RETRY": cases})
            histories = [typed(json.loads(line[5:]), Row) for line in output.splitlines()
                         if line.startswith("ETNA ")]
            return index(histories, NATIVE if inputs is None else inputs)

        independent = observe()
        model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
        driven = observe(model.keys())
    compare(jar, SCENARIO, MODULE, Row, model, driven, independent, controls, traces,
            peer="FilePV + local KMS", control_batch=120, control_key=lambda rows: rows[0][:3])


def stage_wal(work, tree):
    # Make the two harness entry points visible to the launcher's test package.
    # The stock consensus implementation and the tests in the repo stay intact.
    source = HERE.parent / "comet/testdata"
    helpers = {tree / "consensus" / f"etna_{name}.go": source / f"{name}_test.go"
               for name in ("wal", "prevote")}
    restore = work / "etna_restore_test.go"
    for target in (*helpers, restore):
        if os.path.lexists(target):
            raise SystemExit(f"WAL test fixture already exists: {target.name}")
    header, body = (source / "restore_test.go").read_text().split("\n", 1)
    if header != "package consensus_test":
        raise SystemExit("Unexpected WAL fixture package")
    stage_fixtures(work, ("wal_service_test.go",))
    for target, path in helpers.items():
        shutil.copyfile(path, target)
    restore.write_text("package main\n" + body)


def wal_output(output):
    tests = {"TestEtnaWALService" + suffix for suffix in ("", "/retained", "/missing")}
    passed = {line.split()[2] for line in output.splitlines() if line.lstrip().startswith("--- PASS: ")}
    if passed != tests:
        raise SystemExit(f"Unexpected WAL service tests: {sorted(passed)}")
    histories = [typed(json.loads(line[5:]), restart.WalRow) for line in output.splitlines()
                 if line.startswith("ETNA ")]
    return restart.index(histories, restart.WAL)


def verify_wal(jar, revision, traces):
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off", "RUN_ETNA_COMET": ""}
    with TemporaryDirectory() as temp:
        work = Path(temp)
        stock = launcher_tree(work, revision)
        tree = engine_copy(work, env, stock)
        stage_wal(work, tree)
        run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false", "-o", "wal.test", "."],
            work, env=env, timeout=300)

        def observe(refuse):
            return wal_output(run(["./wal.test", "-test.v", "-test.run=^TestEtnaWALService$",
                                   "-test.timeout=60s"], work, timeout=75,
                                  env={**env, "ETNA_WAL_REFUSE": str(refuse)}))

        available = observe(0)
        retried = observe(1)
    if available != retried:
        raise SystemExit("A temporary refusal changed the WAL observations")
    model = restart.index(tlc(jar, "WalReplay", module="WalTrace", row_type=restart.WalRow),
                          restart.WAL)
    compare(jar, "WalReplay", "WalTrace", restart.WalRow, model, available, retried,
            restart.wal_controls, traces, peer="WAL + local KMS")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=SIGNER_REVISION, help="local launcher revision with KMS")
    parser.add_argument("--traces", action="store_true")
    parser.add_argument("--wal", action="store_true",
                        help="also check requests issued by consensus during WAL replay")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna signing service at {revision}", flush=True)
    jar = args.jar.resolve(strict=True)
    verify(jar, revision, args.traces)
    if args.wal:
        verify_wal(jar, revision, args.traces)


if __name__ == "__main__":
    main()
