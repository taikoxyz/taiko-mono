"""Compare consecutive Raiko2 jobs across a refusal, a lost reply and a worker restart."""

import json
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import proof_service
from check import HERE, changed, protocol, run, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from restart import compare

PACKAGES = ("raiko2", "raiko2-sgx-prover", "raiko2-sgx-service")
MODULE = "ProofSuccessTrace"
DRIVEN = {(0, 0, 0), (1, 1, 0), (0, 1, 1), (1, 0, 1), (0, 0, 2), (1, 1, 2), (0, 1, 3), (1, 0, 3)}
NATIVE = {(0, 1, 0), (1, 0, 0), (0, 0, 1), (1, 1, 1), (0, 1, 2), (1, 0, 2), (0, 0, 3), (1, 1, 3)}
Row = namedtuple("Row", "first second mode event p h verified sent rivals outcome "
                        "included finalized head checkpoint blocked same calls")


def actions(logs):
    # Choose only the publisher order and the worker schedule.
    return sorted(logs)


def index(histories, expected):
    logs = {}
    for rows in histories:
        if not rows:
            raise SystemExit("Empty native worker history")
        key = rows[0][:3]
        if key not in expected or key in logs or any(row[:3] != key for row in rows):
            raise SystemExit(f"Mixed or repeated native proof schedule {key}")
        first, second, mode = key
        events = [1, 7] if mode == 1 else [1]
        events += [2] + [3] * first + [4, 5, 6]
        if mode >= 2:
            events += [8, 9] + ([11] if mode == 3 else []) + [10]
        events += [2] + [3] * second + [4]
        if [row.event for row in rows] != events:
            raise SystemExit(f"Incomplete or reordered native proof history {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing native proof histories {expected - logs.keys()}")
    return logs


def controls(logs):
    yield from proof_service.controls(logs)
    for rows in logs.values():
        # Couple a rival publication with a repeated local send and a
        # successful receipt. A field-by-field check alone can miss this.
        for i, row in enumerate(rows):
            if row.event == 4 and rows[i-1].event == 3:
                yield changed(rows, i, sent=row.sent+1, outcome=1)
            if row.event == 8:
                # Swap host retry and lander resubmission without
                # changing the eventual proofs or either receipt.
                restored = next(j for j, r in enumerate(rows) if r.event == 10)
                delta = 1 if row.mode == 2 else -1
                yield rows[:restored] + tuple(r._replace(calls=r.calls+delta)
                                               for r in rows[restored:])
                yield rows[:i] + rows[restored+1:]


def contracts(pin):
    paths = ["layer1/verifiers/InsecureSgxVerifier.sol",
             "layer1/verifiers/compose/AnyVerifier.sol", "layer1/etna/impl/EtnaInbox.sol",
             "shared/signal/EtnaSignalService.sol"]
    with protocol(pin) as work:
        run(["forge", "build", "--offline", *("contracts/" + path for path in paths)], work)
        compiled = {}
        for path in paths:
            name = Path(path).stem
            artifact = work / "out" / f"{name}.sol" / f"{name}.json"
            code = json.loads(artifact.read_bytes())["bytecode"]["object"]
            if not code.startswith("0x") or not bytes.fromhex(code[2:]):
                raise SystemExit(f"Missing creation bytecode for {name}")
            compiled[name] = code
        return compiled


def stage_verifiers(tests, compiled):
    # Swap only the disposable fixture's verifier deployment. The actual
    # Inbox, SignalService and both verifiers are compiled from one pin.
    path = tests / "support/contracts.rs"
    old = 'let verifier = deploy(p, owner, "MockLandProofVerifier", vec![]).await?;'
    text = path.read_text()
    if text.count(old) != 1:
        raise SystemExit("Unrecognized test verifier deployment")
    deployment = """let sgx = deploy(p, owner, "InsecureSgxVerifier",
            (L2_CHAIN_ID, owner, Address::ZERO, Address::ZERO).abi_encode()).await?;
        let verifier = deploy(p, owner, "AnyVerifier",
            (sgx, Address::ZERO, Address::ZERO).abi_encode()).await?;"""
    path.write_text(text.replace(old, deployment))
    bytecode = tests / "bytecode.json"
    artifacts = json.loads(bytecode.read_bytes())
    artifacts.update(compiled)
    bytecode.write_text(json.dumps(artifacts))


def worker_bins(binaries):
    # The service locates the worker next to its own executable.
    service = binaries["raiko2-sgx-service"]
    if (any(binaries[name].name != name for name in PACKAGES) or
            binaries["raiko2-sgx-prover"].parent != service.parent):
        raise SystemExit("Native worker is not the freshly built companion")
    return {"ETNA_SERVICE_BIN": str(binaries["raiko2"]), "ETNA_NATIVE_BIN": str(service)}


def sources():
    paths = [HERE / file for file in ("proof_success.py", "proof_success.rs",
                                     MODULE + ".tla", MODULE + ".cfg")]
    return {**proof_service.sources(), **{path: path.read_bytes() for path in paths}}


def observe(client, executable, pins, model=None):
    case = "native" if model is None else "driven"
    args = None if model is None else actions(model)
    output = run_case(client, executable, pins, f"success::{case}", "ETNA_NATIVE_INPUTS",
                      args, package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Row)
    return index(logs, NATIVE if model is None else DRIVEN)


def stage_native(client, pin):
    proof_service.stage_network(client)
    tests = client / "crates/lander/tests"
    stage_verifiers(tests, contracts(pin))
    shutil.copyfile(HERE / "proof_success.rs", tests / "formal/proof_success.rs")
    with (tests / "formal_service.rs").open("a") as out:
        out.write('\n#[path = "formal/proof_success.rs"]\nmod success;\n')
    return tests


def verify(jar, work, pin, binaries, traces):
    start = sources()
    model = index(tlc(jar, "Backpressure", module=MODULE, row_type=Row), DRIVEN)
    client = stage(work, pin)
    pins = images(client, anvil="LANDER_ANVIL_IMAGE")
    pins.update(worker_bins(binaries))
    stage_native(client, pin)
    build_comet(client)
    executable = build_test(client, "lander", "formal_service")
    if "1 passed" not in run([executable, "--exact", "success::detect_concurrent_posts"], client):
        raise SystemExit("Missing relay concurrency check")
    native = observe(client, executable, pins)
    driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Proof success inputs changed during the run")
    compare(jar, "Backpressure", MODULE, Row, model, driven, native, controls,
            traces, peer="native Raiko2 and Inbox", control_batch=120)


def main(verify_case=verify, description=__doc__):
    args = proof_service.arguments(description)
    with TemporaryDirectory() as temp:
        work = Path(temp)
        binaries = proof_service.build_binaries(args.raiko2_repo, work, PACKAGES,
                                                args.raiko2_revision)
        verify_case(args.jar, work, args.revision, binaries, args.traces)


if __name__ == "__main__":
    main()
