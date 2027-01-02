"""Compare a lander deadline with a surviving or restarted in-memory Raiko2 host."""

import shutil
from collections import namedtuple

import proof_service
import proof_success
from check import HERE, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from restart import compare

MODULE = "HostRestartTrace"
DRIVEN = {(0, 0), (1, 1)}
NATIVE = {(0, 1), (1, 0)}
Row = namedtuple("Row", "cold covered event calls posts replies sent rival outcome same "
                        "included finalized head checkpoint blocked running")


def index(histories, expected=DRIVEN | NATIVE):
    logs = {}
    for rows in histories:
        if not rows:
            raise SystemExit("Empty host restart history")
        key = rows[0][:2]
        if key not in expected or key in logs or any(row[:2] != key for row in rows):
            raise SystemExit(f"Mixed or repeated host restart input {key}")
        cold, covered = key
        extra = [5] if covered else [6] if cold else []
        if [r.event for r in rows] != [1, 2, 3, 4, *extra, 7, 8]:
            raise SystemExit(f"Incomplete or reordered host restart history {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing host restart histories {expected - logs.keys()}")
    return logs


def controls(logs):
    yield from proof_service.controls(logs)
    for rows in logs.values():
        # Keep the same sender and final checkpoint even when the host state changes.
        if rows[0].covered:
            if not rows[0].cold:
                yield tuple(r._replace(running=0) if r.event == 4 else r for r in rows)
            yield tuple(r._replace(calls=2) if r.event >= 7 else r for r in rows)
        elif rows[0].cold:
            yield tuple(r._replace(posts=min(r.posts, 1), running=int(r.event in {2, 3, 4}))
                        for r in rows if r.event != 6)


def sources():
    paths = [HERE / name for name in ("host_restart.rs", "host_restart.py", "LanderStep.tla",
                                      MODULE + ".tla", MODULE + ".cfg")]
    return {**proof_success.sources(), **{path: path.read_bytes() for path in paths}}


def observe(client, executable, pins, model=None):
    case = "native" if model is None else "driven"
    choices = None if model is None else sorted(DRIVEN.intersection(model))
    output = run_case(client, executable, pins, f"success::host_restart::{case}",
                      "ETNA_HOST_INPUTS", choices, package="crates/lander")
    rows = parse(output, (client / "crates/lander").resolve(), Row)
    return index(rows, NATIVE if model is None else DRIVEN)


def build(client, pin):
    tests = proof_success.stage_native(client, pin)
    shutil.copyfile(HERE / "host_restart.rs", tests / "formal/host_restart.rs")
    with (tests / "formal/proof_success.rs").open("a") as out:
        out.write('\n#[path = "host_restart.rs"]\nmod host_restart;\n')
    (tests / "formal_service.rs").rename(tests / "formal_host_restart.rs")
    build_comet(client)
    return build_test(client, "lander", "formal_host_restart")


def verify(jar, work, pin, binaries, traces):
    start = sources()
    # Explore all four schedules, including the cold retry, in the safety
    # and progress checks. Send only the two designated input pairs to Rust.
    model = index(tlc(jar, "Backpressure", module=MODULE, row_type=Row))
    client = stage(work, pin)
    pins = images(client, anvil="LANDER_ANVIL_IMAGE")
    pins.update(proof_success.worker_bins(binaries))
    executable = build(client, pin)
    native = observe(client, executable, pins)
    driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Host restart inputs changed during the run")
    compare(jar, "Backpressure", MODULE, Row, {k: model[k] for k in DRIVEN}, driven, native,
            controls, traces, peer="Raiko2 task retention", control_batch=120)


if __name__ == "__main__":
    proof_success.main(verify, __doc__)
