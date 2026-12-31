"""Compare reference checks, paid receipts and rebuilds across the L1 hash windows."""

import argparse
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, TRACE_SUPPORT, changed, protocol, run, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from estimate_margin import check_quotes
from overlap_trust import estimate_dependencies
from publication import parse
from restart import check_recorded, compare
from wait import index as by_input

MODULE = "ReferenceTrace"
SCENARIO = "Backpressure"
# Reference age when the first proof returns, empty blocks after its estimate,
# and the competing height mined during proving (zero means no competitor).
GRID = {(age, delay, rival)
        for age in (255, 256, 257, 8189, 8190, 8191, 8192) for rival in (0, 2, 4)
        for delay in ((0, 1) if age < 8191 and rival < 4 else (0,))}
NATIVE = {(255, 0, 0), (255, 1, 2), (256, 0, 2), (256, 1, 0), (257, 0, 2),
          (257, 0, 4), (257, 1, 0), (8189, 0, 0), (8189, 0, 4), (8190, 0, 0),
          (8190, 1, 2), (8191, 0, 0), (8191, 0, 4), (8192, 0, 2), (8192, 0, 4)}
DRIVEN = GRID - NATIVE
CROSSINGS = {(255, 1, 0), (255, 1, 2)}
Row = namedtuple("Row", "age delay rival step p h proofs check_age history_reads attempts "
                        "submissions mined_age contract_history receipt outcome checkpoint parent canonical_reads")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda r: r[:3])
    for key, rows in logs.items():
        if (len(rows) not in (2, 3) or [r.step for r in rows] != list(range(1, len(rows)+1))
                or [r.outcome == 1 for r in rows] != [False]*(len(rows)-1) + [True]):
            raise SystemExit(f"Incomplete reference history through idle for {key}")
    return logs


def group(histories):
    # Only a quote at age 256 can change lookup path before inclusion.
    ordinary, retries = [], []
    for rows in histories:
        (retries if rows and rows[0].receipt == 3 else ordinary).append(rows)
    paths = {key: {False: rows} for key, rows in index(ordinary).items()}
    for key, rows in index(retries, CROSSINGS).items():
        paths[key][True] = rows
    return paths


def select(paths, driven):
    # Only the independently classified first receipt can resolve the gas branch.
    if driven.keys() != DRIVEN:
        raise SystemExit("Missing driven reference schedule")
    selected = {}
    for key, rows in driven.items():
        retry = rows[0].receipt == 3
        if retry not in paths[key]:
            raise SystemExit(f"Unexpected gas outcome for {key}")
        selected[key] = paths[key][retry]
    return selected


def require_retry(driven, native):
    if not any(rows[0].receipt == 3 for rows in (*driven.values(), *native.values())):
        raise SystemExit("Neither boundary crossing exercised a paid retry")


def margin_logs(output, workspace):
    logs = index(parse(output, workspace, Row), CROSSINGS)
    check_quotes(output, require_gas=True)
    if any(rows[0].receipt != 1 for rows in logs.values()):
        raise SystemExit("Expected first-attempt settlement with the controlled quote")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[4:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
            if row.receipt == 2:
                # The same frontier can also follow a refusal without a receipt.
                yield changed(rows, i, receipt=0, mined_age=0, submissions=0)
                if row.rival:
                    yield changed(rows, i+1, p=0)
            if row.receipt == 3:
                # Move the history check to the wrong side of the failed receipt.
                yield changed(rows, i, history_reads=1)
                yield changed(rows, i, canonical_reads=1)
                # Preserve the settled tip while replacing the retained job.
                yield changed(rows, i+1, proofs=1, check_age=3, mined_age=4, history_reads=0,
                              contract_history=0, p=row.rival)
        if rows[-1].parent:
            yield tuple(row._replace(parent=0) for row in rows)


def match_artifacts(out, bytecode):
    for name in ("EtnaInbox", "EtnaSignalService", "MockLandProofVerifier", "ERC1967Proxy"):
        unit = "EtnaInboxTestBase" if name == "MockLandProofVerifier" else name
        path = out / f"{unit}.sol" / f"{name}.json"
        code = json.loads(path.read_bytes())["bytecode"]["object"]
        if not code.startswith("0x") or len(code) <= 2 or code != bytecode.get(name):
            raise SystemExit(f"{name} creation bytecode differs from the staged lander")


def verify_contracts(client, pin):
    tests = client / "crates/lander/tests"
    with protocol(pin) as work:
        run(["forge", "build", "--offline", "contracts/layer1/etna/impl/EtnaInbox.sol",
             "contracts/shared/signal/EtnaSignalService.sol", "test/layer1/etna/EtnaInboxTestBase.sol",
             "test/layer1/etna/MockUnzenInbox.sol", "--build-info"], work, timeout=300,
            env={**os.environ, "FOUNDRY_PROFILE": "layer1", "FOUNDRY_FFI": "false"})
        match_artifacts(work / "out/layer1", json.loads((tests / "bytecode.json").read_bytes()))


def prepare(client, pin):
    verify_contracts(client, pin)
    build_comet(client)
    estimate_dependencies(client)


def build(client, pin, *, extra=(), checks=(), support=()):
    prepare(client, pin)
    tests = client / "crates/lander/tests"
    (tests / "formal").mkdir()
    for name in ("included.rs", "estimate.rs", "reference_rpc.rs", *support):
        shutil.copyfile(HERE / name, tests / "formal" / name)
    target = tests / "formal_reference.rs"
    shutil.copyfile(HERE / "reference.rs", target)
    for module in extra:
        shutil.copyfile(HERE / f"{module}.rs", tests / "formal" / f"{module}.rs")
        with target.open("a") as out:
            out.write(f'\n#[path = "formal/{module}.rs"]\nmod {module};\n')
    executable = build_test(client, "lander", "formal_reference")
    for name in ("estimate::decodes_nested_call_context", "estimate::holds_one_successful_estimate",
                 "estimate::only_first_quote_gets_margin",
                 "estimate::requires_matching_covered_estimate_without_submission",
                 "reference_rpc::classifies_history_pins", "reference_rpc::classifies_numbered_reads",
                 *checks):
        if "1 passed" not in run([executable, "--exact", name], client):
            raise SystemExit(f"Missing reference check {name}")
    return executable


def replay(client, executable, pins, case, inputs, traces):
    output = run_case(client, executable, pins, case, "ETNA_REFERENCE_INPUTS", inputs,
                      package="crates/lander")
    if traces:
        for line in output.splitlines():
            if line.startswith(("ETNA-QUOTE ", "ETNA-GAS ", "ETNA ")):
                print(case, line)
    return output


def observe(client, executable, pins, model=None, *, traces=False):
    native = model is None
    case = "native_reference" if native else "driven_reference"
    inputs = None if native else sorted(DRIVEN.intersection(model))
    output = replay(client, executable, pins, case, inputs, traces)
    return index(parse(output, (client / "crates/lander").resolve(), Row),
                 NATIVE if native else DRIVEN)


def sources():
    names = ("reference.py", "reference.rs", "reference_rpc.rs", "included.rs", "estimate.rs",
             "overlap_trust.py", "check.py", "client.py", "devnet.py", "estimate_margin.py", "publication.py",
             "restart.py", "wait.py", MODULE + ".cfg", MODULE + ".tla")
    paths = [HERE / name for name in names] + [*TRACE_SUPPORT, *HERE.parent.glob("*.tla")]
    return {path: path.read_bytes() for path in paths}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna L1 reference windows at {pin}", flush=True)
    start = sources()
    model = group(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client, pin)
        native = observe(client, executable, pins, traces=args.traces)
        driven = observe(client, executable, pins, model, traces=args.traces)
        output = replay(client, executable, pins, "margin_reference", None, args.traces)
        margin = margin_logs(output, (client / "crates/lander").resolve())
    require_retry(driven, native)
    compare(jar, SCENARIO, MODULE, Row, select(model, driven), driven, native,
            controls, False, peer="Anvil reference", control_batch=100,
            control_key=lambda t: t[0][:3])
    rejected = check_recorded(jar, SCENARIO, MODULE, Row, margin, controls)
    print(f"Reference controlled estimate -> TLC: {len(margin)} histories, "
          f"{sum(map(len, margin.values()))} observations, {rejected} negative controls rejected")
    if sources() != start:
        raise SystemExit("Reference comparison inputs changed during the run")


if __name__ == "__main__":
    main()
