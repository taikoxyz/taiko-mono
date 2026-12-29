"""Retry a held batch after a pending rival lands or leaves the local pool."""

from collections import namedtuple

import overlap_trust
import proof_service
import proof_success
from check import HERE, tlc
from client import stage
from devnet import images, run_case
from publication import parse
from restart import compare

MODULE = "PendingTrace"
DRIVEN = {(1, 0), (2, 1)}
NATIVE = {(1, 1), (2, 0)}
Row = namedtuple("Row", "rounds keep event attempts covered sends pending rival_pending nonce "
                        "rival_nonce included finalized simulated head checkpoint local_receipts "
                        "rival_receipts outcome proofs")


def index(histories, expected=DRIVEN | NATIVE):
    logs = {}
    for rows in histories:
        if not rows:
            raise SystemExit("Empty pending history")
        key = rows[0][:2]
        if key not in expected or key in logs or any(row[:2] != key for row in rows):
            raise SystemExit(f"Unexpected pending schedule {key}")
        rounds, keep = key
        events = [1, 2] + [3] * rounds + [4] + ([] if keep else [5]) + [6, 7, 8]
        if [row.event for row in rows] != events:
            raise SystemExit(f"Incomplete or reordered pending history {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing pending schedules {expected - logs.keys()}")
    return logs


def controls(logs):
    yield from proof_service.controls(logs)
    for (rounds, keep), rows in logs.items():
        # Preserve the endpoints while confusing a simulation with inclusion.
        yield tuple(r._replace(included=r.simulated) for r in rows)
        # A retained job would rebuild again instead of waiting on the next poll.
        yield tuple(r._replace(outcome=2) if r.event == 7 else r for r in rows)
        if not keep:
            yield tuple(r._replace(proofs=2) if r.event >= 5 else r for r in rows)
            yield tuple(r._replace(nonce=2) if r.event >= 6 else r for r in rows)
        else:
            yield tuple(r._replace(attempts=rounds + 1) if r.event >= 6 else r for r in rows)


def sources():
    paths = [HERE / name for name in ("pending.rs", "pending.py", MODULE + ".tla", MODULE + ".cfg")]
    return {**overlap_trust.sources(), **{p: p.read_bytes() for p in paths}}


def observe(client, executable, pins, model=None):
    case = "native" if model is None else "driven"
    choices = None if model is None else sorted(DRIVEN.intersection(model))
    output = run_case(client, executable, pins, f"success::overlap_trust::pending::{case}",
                      "ETNA_PENDING_INPUTS", choices, package="crates/lander")
    rows = parse(output, (client / "crates/lander").resolve(), Row)
    return index(rows, NATIVE if model is None else DRIVEN)


def verify(jar, work, pin, binaries, traces):
    start = sources()
    model = index(tlc(jar, "Backpressure", module=MODULE, row_type=Row))
    client = stage(work, pin)
    pins = images(client, anvil="LANDER_ANVIL_IMAGE")
    pins.update(proof_success.worker_bins(binaries))
    executable = overlap_trust.build_peer(client, pin, "pending")
    native = observe(client, executable, pins)
    driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Pending comparison inputs changed during the run")
    compare(jar, "Backpressure", MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, traces, peer="pending rival and lander", control_batch=100)


if __name__ == "__main__":
    proof_success.main(verify, __doc__)
