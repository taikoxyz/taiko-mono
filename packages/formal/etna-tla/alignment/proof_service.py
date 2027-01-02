"""Exercise the stock Etna host through the lander and a controlled worker."""

import argparse
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse, provider_fixture
from restart import compare

HOST = "80c329cb947d78de99550c5c784c0299e05124cf"
HOST_REVISIONS = (
    HOST,
    "e51744fafeca4759d9969d6d9a82ebe0cc60ee19",
    "141167551bf9b35a76f2afef421a6f86ba464bc0",
)
MODULE = "ProofServiceTrace"
Row = namedtuple("Row", "transient early event p h requests same included finalized "
                       "head checkpoint blocked")
DRIVEN = {(0, 0), (1, 1)}
NATIVE = {(0, 1), (1, 0)}


def actions(model):
    # Only control the first worker reply and when the other lander goes first.
    return sorted(model)


def index(traces, expected):
    result = {}
    for rows in traces:
        if not rows:
            raise SystemExit("Empty service observation")
        key = rows[0][:2]
        transient, early = key
        length = 8 + 2 * transient + 4 * (1 - early)
        restarts = [i for i, row in enumerate(rows) if row.event == 9]
        if (key not in expected or key in result or len(rows) != length or
                restarts != ([] if early else [length - 3]) or
                any(row[:2] != key for row in rows)):
            raise SystemExit(f"Unexpected service history {rows}")
        result[key] = rows
    if result.keys() != expected:
        raise SystemExit(f"Missing service schedules {expected - result.keys()}")
    return result


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field, value in zip(row._fields, row):
                yield changed(rows, i, **{field: value + 1})


def sources():
    files = ["proof_service.py", "proof_service.rs", "service_worker.rs", "included.rs",
             "publication.py", "client.py", "devnet.py", "check.py", "restart.py",
             "PressureSteps.tla", MODULE + ".tla", MODULE + ".cfg"]
    inputs = [HERE / name for name in files] + list(HERE.parent.glob("*.tla"))
    return {path: path.read_bytes() for path in inputs}


def stage_network(client):
    # The host's built-in taiko_dev_l1 profile uses 32382. Only change the
    # disposable Anvil startup and its matching assertion in test-harness.
    harness = client / "crates/test-harness/src"
    path = harness / "anvil.rs"
    text = path.read_text()
    for pattern in ('"--chain-id",\n                    "31337",',
                    'ensure!(chain_id == 31337, "unexpected standalone anvil chain id {chain_id}");'):
        if text.count(pattern) != 1:
            raise SystemExit("Unrecognized standalone Anvil configuration")
        text = text.replace(pattern, pattern.replace("31337", "32382"))
    path.write_text(text)
    shutil.copyfile(HERE / "service_worker.rs", harness / "service_worker.rs")
    with (harness / "lib.rs").open("a") as out:
        out.write("\npub mod service_worker;\n")
    tests = client / "crates/lander/tests"
    (tests / "formal").mkdir()
    shutil.copyfile(HERE / "included.rs", tests / "formal/included.rs")
    (tests / "formal_service.rs").write_text(provider_fixture(client, "proof_service.rs"))


def build_binaries(repo, work, packages, host=HOST):
    # Materialize the locked Git object. Never read the caller's .env or
    # build the contents of its possibly unrelated working tree.
    if host not in HOST_REVISIONS:
        raise SystemExit("Unknown Raiko2 revision")
    revision = run(["git", "rev-parse", "--verify", host + "^{commit}"], repo).strip()
    if revision != host:
        raise SystemExit("Unexpected Raiko2 revision")
    temp = work / "host"
    temp.mkdir()
    archive = work / "host.tar"
    run(["git", "archive", "--format=tar", "-o", archive, revision], repo)
    run(["tar", "-xf", archive], temp)
    env = dict(os.environ)
    env["CARGO_TARGET_DIR"] = str(Path(env.get("ETNA_SERVICE_TARGET", temp / "target")).resolve())
    env.setdefault("CARGO_PROFILE_DEV_DEBUG", "0")
    env.setdefault("CARGO_PROFILE_DEV_INCREMENTAL", "false")
    selected = [argument for package in packages for argument in ("-p", package)]
    output = run(["cargo", "build", "--offline", "--locked", "--message-format=json-render-diagnostics",
                  *selected, "--bins", "--no-default-features", "--features", "raiko2/etna-host"],
                 temp, env=env, timeout=1800)
    binaries = {}
    for event in map(json.loads, output.splitlines()):
        if event.get("executable") and event["target"]["name"] in packages:
            name = event["target"]["name"]
            if name in binaries:
                raise SystemExit(f"Duplicate Cargo binary {name}")
            binaries[name] = Path(event["executable"]).resolve(strict=True)
    if binaries.keys() != set(packages):
        raise SystemExit(f"Missing Cargo binaries {set(packages) - binaries.keys()}")
    return binaries


def build_host(repo, work, host=HOST):
    return str(build_binaries(repo, work, ["raiko2"], host)["raiko2"])


def observe(client, executable, pins, model=None):
    test = "native" if model is None else "driven"
    args = None if model is None else actions(model)
    output = run_case(client, executable, pins, test, "ETNA_SERVICE_INPUTS", args,
                      package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Row)
    return index(logs, NATIVE if model is None else DRIVEN)


def verify(jar, work, pin, service, traces):
    start = sources()
    model = index(tlc(jar, "Backpressure", module=MODULE, row_type=Row), DRIVEN)
    client = stage(work, pin)
    pins = images(client, anvil="LANDER_ANVIL_IMAGE")
    pins["ETNA_SERVICE_BIN"] = service
    stage_network(client)
    build_comet(client)
    executable = build_test(client, "lander", "formal_service")
    native = observe(client, executable, pins)
    driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Proof comparison inputs changed during the run")
    compare(jar, "Backpressure", MODULE, Row, model, driven, native, controls,
            traces, peer="Raiko2 host", control_batch=140)


def arguments(description):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--raiko2-repo", required=True, type=Path)
    parser.add_argument("--raiko2-revision", choices=HOST_REVISIONS, default=HOST,
                        help="exact revision for the host and its companion binaries")
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    args.jar = args.jar.resolve(strict=True)
    args.raiko2_repo = args.raiko2_repo.resolve(strict=True)
    args.revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                         args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna lander at {args.revision} with Raiko2 at {args.raiko2_revision}", flush=True)
    return args


def main():
    args = arguments(__doc__)
    with TemporaryDirectory() as temp:
        work = Path(temp)
        service = build_host(args.raiko2_repo, work, args.raiko2_revision)
        verify(args.jar, work, args.revision, service, args.traces)


if __name__ == "__main__":
    main()
