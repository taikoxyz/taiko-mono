"""Select a sibling L1 branch after importing a non-final landing in the pinned geth."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import final_reorg
import peer_pool
import recovery_lag
import recovery_node
import recovery_reorg
import resubmit
import snapshot_reorg
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import images
from restart import compare
from wait import index as by_input

MODULE = "ReorgTrace"
SCENARIO = peer_pool.SCENARIO
GO_TEST = "peer_reorg_test.go"
GRID = {(*k, b) for k in peer_pool.GRID for b in range(3)}
NATIVE = {(p, r, d, b) for p, r, d, b in GRID if (p // 2 + r + d // 2 + b) % 2}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix route depth branch event head held receipt receipt_branch nonce "
                        "pending_nonce paid tip stored_a stored_b submit")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:4])
    for key, rows in logs.items():
        events = [1, 2, 3, 4, 5] if key[3] == 0 else [1, 2, 3, 4]
        if [r.event for r in rows] != events:
            raise SystemExit(f"Incomplete L1 branch history for {key}")
    return logs


def match_import(direct, logs):
    if {key[:3] for key in logs} != direct.keys():
        raise SystemExit("Reorg and direct import have different schedules")
    for key, rows in logs.items():
        parent, selected = direct[key[:3]][:2]
        for row, prior in zip(rows[:3], (parent, selected, selected), strict=True):
            if ((row.held, row.receipt, row.nonce, row.pending_nonce, row.paid, row.tip) !=
                    (prior.held, prior.receipt, prior.nonce, prior.pending_nonce, prior.paid, prior.tip)):
                raise SystemExit(f"Reorg disagrees with direct import for {key} at {row.event}")
        if any(row.stored_a != selected.receipt for row in rows[1:]):
            raise SystemExit(f"Lost the imported transaction by block hash for {key}")


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[5:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        if rows[0].branch == 0:
            yield changed(rows, 4, submit=3-rows[4].submit)
        else:
            # A transaction can keep its hash and block number when it moves.
            yield changed(rows, 3, receipt_branch=1)
            yield changed(rows, 3, receipt=3-rows[3].receipt)


def observe(directory, fixtures, model=None, *, traces=False):
    native = model is None
    if not native and model.keys() != GRID:
        raise SystemExit("Missing L1 branch inputs")
    output = peer_pool.run_peer(directory, fixtures, "^Test(PeerReorg|ReorgBranchIdentity)$",
                                "ETNA_REORG_INPUTS", None if native else DRIVEN.intersection(model))
    return peer_pool.read(output, "ETNA_REORG ", Row, index, NATIVE if native else DRIVEN,
                          traces=traces, native=native)


def sources():
    files = ("reorg.py", "testdata/" + GO_TEST, MODULE + ".cfg", MODULE + ".tla",
             "final_reorg.py", "final_reorg.rs", "fork_rpc.rs", "final_anchor.rs",
             final_reorg.MODULE + ".cfg", final_reorg.MODULE + ".tla",
             "recovery_lag.py", "recovery_lag.rs", recovery_lag.MODULE + ".cfg", recovery_lag.MODULE + ".tla",
             "recovery_node.py", "recovery_node.rs", recovery_node.MODULE + ".cfg", recovery_node.MODULE + ".tla",
             "recovery_reorg.py", "recovery_reorg.rs", "recovery_work.rs", "testdata/" + recovery_reorg.GO_TEST,
             recovery_reorg.MODULE + ".cfg", recovery_reorg.MODULE + ".tla",
             "snapshot_reorg.py", "snapshot_reorg.rs", "testdata/" + snapshot_reorg.GO_TEST,
             snapshot_reorg.MODULE + ".cfg", snapshot_reorg.MODULE + ".tla")
    return {**peer_pool.sources(), **{HERE / name: (HERE / name).read_bytes() for name in files}}


def replay(jar, directory, captures, fixtures, *, traces=False):
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    imports = peer_pool.index(tlc(jar, SCENARIO, module=peer_pool.MODULE, row_type=peer_pool.Row))
    match_import(imports, model)
    peer_pool.match_capture(captures, imports)
    native = observe(directory, fixtures, traces=traces)
    driven = observe(directory, fixtures, model, traces=traces)
    match_import(imports, {**native, **driven})
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="geth reorg", control_batch=60,
            control_key=lambda t: t[0][:4])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna L1 branch switch at {pin}", flush=True)
    start = sources()
    with TemporaryDirectory() as temp:
        directory = Path(temp) / "geth"
        peer_pool.build(directory, pin, extra=(GO_TEST, snapshot_reorg.GO_TEST, recovery_reorg.GO_TEST))
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = resubmit.build(client, pin, snapshots=True)
        captures, fixtures = peer_pool.capture(jar, client, executable, pins, traces=args.traces)
        replay(jar, directory, captures, fixtures, traces=args.traces)
        shutil.copy2(directory / "peer.test", fixtures.parent / "fork.test")
        snapshot_reorg.replay(jar, client, executable, traces=args.traces)
        views = final_reorg.replay(jar, client, executable, traces=args.traces)
        forks = recovery_reorg.replay(jar, client, executable, traces=args.traces)
        nodes = stage(Path(temp) / "nodes", pin)
        snapshot_reorg.stage_nodes(nodes, client / "crates/lander")
        final_reorg.anchors(nodes, views, traces=args.traces)
        recovery_node.replay(jar, nodes, forks, traces=args.traces)
        recovery_lag.replay(jar, nodes, forks, traces=args.traces)
    if sources() != start:
        raise SystemExit("L1 branch comparison inputs changed during the run")


if __name__ == "__main__":
    main()
