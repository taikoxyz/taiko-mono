"""Compare the latest landing with the node's view at each finalized header."""

import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, changed, run, tlc
from client import stage
from publication import parse
from restart import compare
from snapshot_reorg import SCENARIO, run_fork
from wait import index as by_input

MODULE = "FinalReorgTrace"
GRID = {(p, 2, a, land, b, late)
        for p in (0, 2) for a in (1, 3) for land in (0, 1)
        for b in (1, 3) for late in (0, 1) if not late or (land and b == 3)}
NATIVE = {k for k in GRID if (k[0] // 2 + k[2] // 2 + k[3] + k[4] // 2 + k[5]) % 2}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix route depth branch depth_b late event head latest "
                 "final_depth checkpoint parent old_first old_tip new_tip")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:6])
    for key, rows in logs.items():
        events = (1, 2, 3) if key[4] == 1 else (1, 2, 3, 4)
        if tuple(row.event for row in rows) != events:
            raise SystemExit(f"Incomplete finality history for {key}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[7:]:
                old = getattr(row, field)
                if field in ("old_first", "old_tip", "new_tip"):
                    wrong = old % 3 + 1
                elif field == "head":
                    wrong = 3 - old
                elif field == "final_depth":
                    wrong = 1 if old == 0 else 0
                else:
                    wrong = 2 if old == 0 else 0
                yield changed(rows, i, **{field: wrong})


AnchorRow = namedtuple("AnchorRow", "prefix route depth branch depth_b late event final_depth "
                       "checkpoint old_first old_tip own confirmation reads")


def check_anchors(model, histories):
    actual = index(histories, model.keys())
    for key, rows in model.items():
        # Each branch starts one confirmation. Six seconds on the fake
        # clock give six reads on A and on B. Continuing the B timer
        # at B1 gives two more reads. The first read at the tip confirms.
        counts = (6, 6, 1) if key[4] == 1 else (6, 6, 2, 1)
        for row, got, reads in zip(rows, actual[key], counts, strict=True):
            head = row.old_tip if row.head == 1 else row.new_tip
            want = AnchorRow(*key, row.event, row.final_depth, row.checkpoint,
                             row.old_first, row.old_tip, head, head, reads)
            if got != want:
                raise SystemExit(f"Anchor confirmation mismatch. Expected {want}, got {got}")


def anchors(pin, lander, model, *, traces):
    # Use a separate archive. The unit module needs the private read_anchor
    # helper in app::finalize, and receives only schedules and the geth inputs.
    with TemporaryDirectory() as root:
        client = stage(Path(root), pin)
        workspace = client / "crates/abci"
        app = workspace / "src/app"
        for name in ("fork_rpc.rs", "final_anchor.rs"):
            shutil.copyfile(HERE / name, app / name)
        with (app / "finalize.rs").open("a") as source:
            source.write('\n#[cfg(test)]\n#[path = "final_anchor.rs"]\nmod final_anchor;\n')
        shutil.copy2(lander / "fork.test", workspace / "fork.test")
        shutil.copytree(lander / "pool-fixtures", workspace / "pool-fixtures")
        env = {k: v for k, v in os.environ.items() if not k.startswith("ETNA_")}
        env.update(ETNA_FINAL_ANCHOR=json.dumps(sorted(model)))
        env.setdefault("CARGO_PROFILE_TEST_DEBUG", "0")
        env.setdefault("CARGO_INCREMENTAL", "0")
        output = run(["cargo", "test", "--offline", "--locked", "-p", "abci", "--lib",
                      "app::finalize::final_anchor::follow", "--", "--exact", "--ignored",
                      "--show-output"], client, env=env, timeout=1200)
        histories = parse(output, workspace.resolve(), AnchorRow)
        check_anchors(model, histories)
        if traces:
            for line in output.splitlines():
                if line.startswith("ETNA "):
                    print("final_anchor::follow", line)
        print(f"ABCI confirmations: {len(histories)} histories, {sum(map(len, histories))} confirmation observations")


def replay(jar, client, executable, pin, *, traces=False):
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    case = "snapshot_reorg::final_reorg::"
    native = index(run_fork(client, executable, case + "native", Row, traces), NATIVE)
    inputs = sorted(DRIVEN.intersection(model))
    driven = index(run_fork(client, executable, case + "driven", Row, traces,
                            ETNA_FINAL_REORG_INPUTS=inputs), DRIVEN)
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="geth finality", control_batch=108,
            control_key=lambda t: t[0][:6])
    anchors(pin, client / "crates/lander", model, traces=traces)
