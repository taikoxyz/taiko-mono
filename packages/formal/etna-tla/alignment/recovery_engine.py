"""Replay payload and forkchoice calls around a store interruption against isolated Reth instances."""

import shutil
from collections import Counter, namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import recovery_store as store
from check import HERE, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from recovery_rollover import options
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryEngineTrace"
SCENARIO = "RecoveryEngine"
Row = namedtuple("Row", "accepted live replay missing restart step restored_head restored_safe restored_final held "
                        "payload prehead presafe prefinal "
                        "head requested_safe settled latest safe finalized")
STREAMS = {(0, 0, 1, 0), (0, 0, 1, 1), (1, 0, 1, 0), (1, 1, 0, 0), (1, 1, 1, 0)}
GRID = {(*stream, restart) for stream in STREAMS for restart in (0, 1, 3)}


def index(histories):
    logs = index_inputs(histories, GRID, inputs=lambda row: row[:5])
    for key, rows in logs.items():
        if tuple(r.step for r in rows) != (0, 1, 2, 3):
            raise SystemExit(f"Incomplete execution history for {key}")
    return logs


def check_restarts(engines):
    """A target restart must preserve the no-restart sequence through the successor."""
    for key, rows in engines.items():
        restart = key[-1]
        uninterrupted = engines[(*key[:4], 0)]
        for i, (baseline, actual) in enumerate(zip(uninterrupted, rows, strict=True)):
            expected = baseline._replace(restart=restart, restored_head=0, restored_safe=0,
                                         restored_final=0, held=0)
            if restart and i == restart:
                last = uninterrupted[i-1]
                # Query both stored heights. Bit 0 names the parent at 4.
                # Bit 1 names 5 only when forkchoice made it canonical.
                expected = expected._replace(restored_head=last.latest, restored_safe=last.safe,
                                             restored_final=last.finalized, held=3 if last.latest == 5 else 1)
            if actual != expected:
                raise SystemExit(f"Wrong execution restart at {key}, step {i}. Expected {expected}, got {actual}")


def check_streams(stores, engines):
    """Project the validated ABCI calls, independently of the engine's public tags."""
    if stores.keys() != store.GRID or engines.keys() != GRID:
        raise SystemExit("Incomplete store or execution inputs")
    check_restarts(engines)
    counts = Counter()
    for key, rows in stores.items():
        _, _, stop, sibling, advance = key
        stream = int(not sibling), int(stop >= 1), int(stop <= 2), int(advance == 3)
        # Accepted ProcessProposal submits a payload even at stop 0. Only
        # real cold FinalizeBlock submits it again. Saved replies do neither.
        parent = 130
        for r, observed in zip(rows, engines[(*stream, 0)], strict=True):
            submitted = r.accepted or (r.step == 2 and r.finals)
            # Compare on the original height scale. Zero FCU fields stay
            # absent, distinct from a hash for the common checkpoint 126.
            expected = (r.step, r.block if submitted else 0, parent,
                        r.block if r.finals else 0, r.safe, r.settled, r.el)
            actual = (observed.step, original(observed.payload), observed.prehead + 126,
                      original(observed.head), original(observed.requested_safe),
                      original(observed.settled), observed.latest + 126)
            if actual != expected:
                raise SystemExit(f"Store {key}, step {r.step} expected {expected}, stream {stream} gave {actual}")
            parent = r.el
        # On reopen the app may need the parent even with the EL one block
        # ahead. Also check the file saved by the end of the handshake.
        for step in (1, 3):
            restored = engines[(*stream, step)][step]
            disk = rows[step-1].disk
            if disk not in (130, 131) or not restored.held & (1 << (disk - 130)):
                raise SystemExit(f"Store {key} needs state {disk} at step {step}")
        counts[stream] += 1
    if counts.keys() != STREAMS:
        raise SystemExit("Missing execution stream")
    return counts


def original(height):
    return height + 126 if height else 0


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[5:]:
                altered = row._replace(**{field: getattr(row, field) ^ 1})
                yield rows[:i] + (altered,) + rows[i+1:]


def observe(client, executable, pins, model=None):
    test = "native" if model is None else "driven"
    args = None if model is None else sorted(model)
    output = run_case(client, executable, pins, test, "ETNA_ENGINE_INPUTS", args,
                      package="crates/lander")
    return index(parse(output, (client / "crates/lander").resolve(), Row))


def sources():
    names = ("recovery_engine.py", "recovery_engine.rs", "commit.rs", "recovery_el.rs", "recovery_store.py",
             "RecoveryCommittee.tla", "check.py", "client.py", "devnet.py", "restart.py",
             "publication.py", "wait.py", "recovery_rollover.py")
    modules = [m + ext for m in (MODULE, store.MODULE) for ext in (".cfg", ".tla")]
    return {name: (HERE / name).read_bytes() for name in (*names, *modules)}


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna execution replay at {revision}", flush=True)
    start = sources()
    stores = store.index(tlc(jar, store.SCENARIO, module=store.MODULE, row_type=store.Row))
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    counts = check_streams(stores, model)
    print(f"Store histories per execution stream {sorted(counts.items())}", flush=True)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        tests = client / "crates/lander/tests"
        for src, dst in (("recovery_engine.rs", "formal_engine.rs"), ("commit.rs", "support/formal_commit.rs"),
                         ("recovery_el.rs", "support/formal_el.rs")):
            if (tests / dst).exists():
                raise SystemExit(f"Fixture path already in use at {dst}")
            shutil.copyfile(HERE / src, tests / dst)
        build_comet(client)
        executable = build_test(client, "lander", "formal_engine")
        native = observe(client, executable, pins)
        check_streams(stores, native)
        driven = observe(client, executable, pins, model)
        check_streams(stores, driven)
    if sources() != start:
        raise SystemExit("Execution comparison inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="Alethia Reth")


if __name__ == "__main__":
    main()
