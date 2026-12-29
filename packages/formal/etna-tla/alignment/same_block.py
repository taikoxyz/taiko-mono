"""Compare landing estimates before and after the competing transaction enters the pool."""

import shutil
from collections import namedtuple

import overlap_trust
import proof_service
import proof_success
from check import HERE, tlc
from client import stage
from devnet import images, run_case
from publication import parse
from restart import compare

MODULE = "SameBlockTrace"
DRIVEN = {(1, 1), (2, 0), (1, 2)}
NATIVE = {(1, 0), (2, 1), (2, 2)}
Row = namedtuple("Row", "prefix timing event pending rival_pending nonce rival_nonce first "
                        "local rival outcome included finalized parent head checkpoint blocked blocks simulated quote")


def schedule(rows, expected):
    if not rows:
        raise SystemExit("Empty same-block history")
    key = rows[0][:2]
    if key not in expected or any(r[:2] != key for r in rows):
        raise SystemExit(f"Mixed or unexpected same-block history {key}")
    # The first local receipt selects the retry branch, never the final checkpoint.
    retry = any(r.event == 4 and r.local == 3 for r in rows)
    if retry and key != (1, 1):
        raise SystemExit(f"Unexpected re-estimate for {key}")
    events = [1, 2]
    if key[1] == 2:
        events.append(8)
    if key != (2, 2):
        events.append(3)
    events.extend([4, 5, 6, 7] if retry else [4, 7])
    if [r.event for r in rows] != events:
        raise SystemExit(f"Incomplete or reordered same-block history {key}")
    return key, retry


def group(histories):
    paths = {key: {} for key in DRIVEN | NATIVE}
    for rows in histories:
        key, retry = schedule(rows, paths)
        if retry in paths[key]:
            raise SystemExit(f"Repeated same-block outcome {key}")
        paths[key][retry] = rows
    for key, options in paths.items():
        if options.keys() != ({False, True} if key == (1, 1) else {False}):
            raise SystemExit(f"Missing same-block outcome {key}")
    return paths


def index(histories, expected):
    logs = {}
    for rows in histories:
        key, _ = schedule(rows, expected)
        if key in logs:
            raise SystemExit(f"Repeated same-block input {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing same-block inputs {expected - logs.keys()}")
    return logs


def select(paths, driven):
    if driven.keys() != DRIVEN:
        raise SystemExit("Missing same-block comparison")
    return {key: paths[key][schedule(rows, DRIVEN)[1]] for key, rows in driven.items()}


def controls(logs):
    yield from proof_service.controls(logs)
    for rows in logs.values():
        # Reading the pending block as the mined tip falsely shows inclusion.
        yield tuple(r._replace(included=r.simulated) for r in rows)
        # Preserve both endpoints and both receipt statuses.
        yield tuple(r._replace(blocks=2) if r.blocks else r for r in rows)
        yield tuple(r._replace(first=3-r.first) if r.blocks else r for r in rows)
        if rows[0][:2] == (2, 2):
            # A pending refusal neither mines a revert nor consumes a nonce.
            yield tuple(r._replace(quote=1) for r in rows)
            yield tuple(r._replace(local=2, nonce=1) if r.blocks else r for r in rows)


def sources():
    paths = [HERE / name for name in ("same_block.rs", "same_block.py", MODULE + ".tla",
                                      MODULE + ".cfg")]
    return {**overlap_trust.sources(), **{p: p.read_bytes() for p in paths}}


def observe(client, executable, pins, model=None):
    case = "native" if model is None else "driven"
    choices = None if model is None else sorted(DRIVEN.intersection(model))
    output = run_case(client, executable, pins, f"success::overlap_trust::same_block::{case}",
                      "ETNA_BLOCK_INPUTS", choices, package="crates/lander")
    rows = parse(output, (client / "crates/lander").resolve(), Row)
    return index(rows, NATIVE if model is None else DRIVEN)


def fifo(client):
    # Both senders use unmodified fee estimates. Choose their order only on
    # the isolated test miner and verify it independently in the mined block.
    path = client / "crates/test-harness/src/anvil.rs"
    text = path.read_text()
    marker = '"--slots-in-an-epoch",'
    if text.count(marker) != 1 or '"--order' in text:
        raise SystemExit("Unrecognized Anvil transaction ordering configuration")
    path.write_text(text.replace(marker, '"--order", "fifo",\n                    ' + marker))


def build(client, pin):
    target = overlap_trust.stage_race(client, pin)
    fifo(client)
    dest = target.parent / "formal"
    shutil.copyfile(HERE / "same_block.rs", dest / "same_block.rs")
    with (dest / "overlap_trust.rs").open("a") as out:
        out.write('\n#[path = "same_block.rs"]\nmod same_block;\n')
    target = target.rename(target.with_name("formal_block.rs"))
    return overlap_trust.build_race(client, target.stem)


def verify(jar, work, pin, binaries, traces):
    start = sources()
    paths = group(tlc(jar, "Backpressure", module=MODULE, row_type=Row))
    client = stage(work, pin)
    pins = images(client, anvil="LANDER_ANVIL_IMAGE")
    pins.update(proof_success.worker_bins(binaries))
    executable = build(client, pin)
    native = observe(client, executable, pins)
    driven = observe(client, executable, pins, paths)
    if sources() != start:
        raise SystemExit("Same-block inputs changed during the run")
    compare(jar, "Backpressure", MODULE, Row, select(paths, driven), driven, native, controls,
            traces, peer="two landings in one L1 block", control_batch=100)


if __name__ == "__main__":
    proof_success.main(verify, __doc__)
