"""Track one landing through transaction manager retries without a second runner step."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import reference
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import images, run_case
from publication import parse
from restart import compare
from wait import index as by_input

MODULE = "ResubmitTrace"
SCENARIO = "Backpressure"
# A competitor lands a prefix during proving, followed by fee ticks while
# the local transaction is pending. The miner can retain or evict the transaction.
GRID = {(h, n, drop) for h in (0, 2) for n in (0, 1, 2) for drop in (0, 1)}
NATIVE = {(0, 0, 1), (0, 1, 0), (0, 2, 1), (2, 0, 0), (2, 1, 1), (2, 2, 0)}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix rounds evict event estimates covered sends pool nonce receipt paid "
                        "included pending finalized records final_records snapshot outcome")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:3])
    for key, rows in logs.items():
        _, rounds, evict = key
        if [r.event for r in rows] != [1, 2] + [3] * rounds + [4, 5] * evict + [6, 7, 8, 9]:
            raise SystemExit(f"Incomplete resubmission history for {key}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[4:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        if rows[-1].evict:
            # A superseded hash or two charges can leave the correct tip.
            for fields in (dict(receipt=1), dict(nonce=2, paid=2)):
                yield tuple(r._replace(**fields) if r.event >= 6 else r for r in rows)


def build(client, pin):
    return reference.build(client, pin, extra=("three_evidence", "resubmit"),
                           checks=("three_evidence::checks_record_identity",
                                   "three_evidence::checks_verifier_trace",
                                   "three_evidence::checks_checkpoint_pins",
                                   "three_evidence::checks_signal_record", "resubmit::checks_replacement"))


def observe(client, executable, pins, model=None, *, traces=False):
    native = model is None
    if not native and model.keys() != GRID:
        raise SystemExit("Missing resubmission inputs")
    case = "resubmit::native" if native else "resubmit::driven"
    inputs = None if native else sorted(DRIVEN.intersection(model))
    output = run_case(client, executable, pins, case, "ETNA_RESUBMIT_INPUTS", inputs,
                      package="crates/lander")
    if traces:
        for line in output.splitlines():
            if line.startswith("ETNA "):
                print(case, line, flush=True)
    return index(parse(output, (client / "crates/lander").resolve(), Row),
                 NATIVE if native else DRIVEN)


def sources():
    files = ("resubmit.py", "resubmit.rs", "three_evidence.rs", MODULE + ".cfg", MODULE + ".tla")
    return {**reference.sources(), **{HERE / name: (HERE / name).read_bytes() for name in files}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna transaction manager at {pin}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client, pin)
        native = observe(client, executable, pins, traces=args.traces)
        driven = observe(client, executable, pins, model, traces=args.traces)
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="Anvil resubmission", control_batch=96,
            control_key=lambda t: t[0][:3])
    if sources() != start:
        raise SystemExit("Resubmission comparison inputs changed during the run")


if __name__ == "__main__":
    main()
