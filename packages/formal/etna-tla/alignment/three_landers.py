"""Compare three landers across two consecutive L1 blocks and their finalized views."""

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
from same_block import fifo
from wait import index as by_input

MODULE = "ThreeLanderTrace"
SCENARIO = "Backpressure"
# First landing height, peer target, peer proof parent, local release order.
# Waiting until the peer has mined only fits two blocks if it covers height four.
GRID = {(a, b, p, t) for a in (1, 2) for b in (3, 4) for p in (0, a)
        for t in range(3 if b == 3 else 4)}
NATIVE = {(a, b, p, t) for a, b, p, t in GRID if (p == 0) == ((a+b+t) % 2 == 0)}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix target parent timing event block local_pool peer_pool "
                        "local_nonce peer_nonce quote first local_receipt peer_receipt outcome "
                        "included pending finalized records final_records parent3 parent4 snapshot signals final_signals")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:4])
    for key, rows in logs.items():
        _, target, _, timing = key
        events = [1, 2, 3]
        if timing != 3:
            events.append(4)
        events.append(5)
        if timing == 2 and target == 4:
            events.append(6)
        if [r.event for r in rows] != events + [7, 8, 9]:
            raise SystemExit(f"Incomplete three-lander history for {key}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            if row.snapshot == 2:
                yield changed(rows, i, snapshot=0)
                yield changed(rows, i, snapshot=1)
            for field in Row._fields[5:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        # Preserve the final height while changing the successful ancestry or cost.
        if rows[-1].parent4:
            yield tuple(r._replace(parent4=0) for r in rows)
        if rows[-1].parent3:
            yield tuple(r._replace(records=r.records & ~4, parent3=0, parent4=r.prefix)
                        if r.event >= 5 else r for r in rows)
        if rows[-1].signals & 4:
            yield tuple(r._replace(signals=r.signals & ~4, final_signals=r.final_signals & ~4)
                        for r in rows)
        if rows[-1].local_nonce:
            yield tuple(r._replace(local_nonce=0, local_receipt=0) for r in rows)


def build(client, pin):
    fifo(client)
    return reference.build(client, pin, extra=("three_evidence", "three_landers"),
                           checks=("three_evidence::checks_record_identity",
                                   "three_evidence::checks_verifier_trace",
                                   "three_evidence::checks_checkpoint_pins",
                                   "three_evidence::checks_signal_record"))


def observe(client, executable, pins, model=None, *, traces=False):
    native = model is None
    if not native and model.keys() != GRID:
        raise SystemExit("Missing three-lander schedules")
    case = "three_landers::native" if native else "three_landers::driven"
    inputs = None if native else sorted(DRIVEN.intersection(model))
    output = run_case(client, executable, pins, case, "ETNA_THREE_INPUTS", inputs,
                      package="crates/lander")
    if traces:
        for line in output.splitlines():
            if line.startswith("ETNA "):
                print(case, line, flush=True)
    return index(parse(output, (client / "crates/lander").resolve(), Row),
                 NATIVE if native else DRIVEN)


def sources():
    files = ("three_landers.py", "three_evidence.rs", "three_landers.rs", "same_block.py",
             MODULE + ".cfg", MODULE + ".tla")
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
    print(f"Etna three landers at {pin}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client, pin)
        native = observe(client, executable, pins, traces=args.traces)
        driven = observe(client, executable, pins, model, traces=args.traces)
    compare(jar, SCENARIO, MODULE, Row, {key: model[key] for key in DRIVEN}, driven,
            native, controls, False, peer="Anvil three landers", control_batch=96,
            control_key=lambda t: t[0][:4])
    if sources() != start:
        raise SystemExit("Three-lander comparison inputs changed during the run")


if __name__ == "__main__":
    main()
