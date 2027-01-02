"""Check an offline-pruned CometBFT peer and a joining node's block pool."""

import argparse
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, ROOT, REVISION, changed, run, tlc
from restart import compare, stock_consensus, typed
from wait import index as by_input

MODULE = "PrunedPeerTrace"
INPUTS = {(base, offer) for base in (3, 4) for offer in (base - 1, base)}
NATIVE = {(base, offer) for base in range(2, 7) for offer in (base - 1, base)}
Row = namedtuple("Row", "base offer event height source floor body seen header commit "
                        "prefix limit caught first second disk applied")


def index(histories, expected=INPUTS, *, order=(1, 2)):
    logs = by_input(histories, expected, inputs=lambda row: (row.base, row.offer))
    for key, rows in logs.items():
        overlap = tuple(row.source for row in rows if row.event == 4 and row.height == row.base)
        if overlap != order:
            raise SystemExit(f"Expected overlap replies {order} for {key}, got {overlap}")
    return logs


def controls(logs):
    bad = []
    for trace in logs.values():
        for i, row in enumerate(trace):
            bad.append(trace[:i] + trace[i + 1:])
            # Either source may answer first at the overlap. Reversing two
            # different heights still violates the controlled delivery order.
            if (i and row.event == trace[i - 1].event == 4
                    and row.height != trace[i - 1].height):
                bad.append((*trace[:i - 1], row, trace[i - 1], *trace[i + 1:]))
            if row.event == 4:
                bad.append(changed(trace, i, source=3 - row.source))
            if row.event in (4, 5):
                bad.append(changed(trace, i, height=row.height + 1))
            # Flip each observed store/pool field separately, preserving the
            # recovery suffix even if the altered value is transient.
            for field in Row._fields[5:]:
                bad.append(changed(trace, i, **{field: getattr(row, field) ^ 1}))
    return bad


def verify(jar, revision, traces):
    # Only the launcher's pinned dependency graph is needed. Do not compile
    # the Etna app or inherit the caller's workspace replacements.
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off"}
    with TemporaryDirectory() as temp:
        work = Path(temp)
        for name in ("go.mod", "go.sum"):
            source = f"{revision}:packages/taiko-client-rs/tools/etna-comet/{name}"
            (work / name).write_text(run(["git", "show", source], ROOT))
        stock_consensus(work, "--pin-only")
        shutil.copy(HERE / "testdata" / "pruned_peer_test.go", work)
        run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false", "-o", "peer.test", "."],
            work, env=env, timeout=300)

        def observe(inputs):
            schedules = "" if inputs is None else json.dumps(sorted(inputs))
            output = run(["./peer.test", "-test.v", "-test.timeout=60s"], work,
                         env={**env, "ETNA_PRUNED_PEER": schedules}, timeout=75)
            rows = (typed(json.loads(line[5:]), Row) for line in output.splitlines()
                    if line.startswith("ETNA "))
            return index(rows, NATIVE, order=(2, 1)) if inputs is None else index(rows)

        native = observe(None)
        model = index(tlc(jar, "PrunedPeer", module=MODULE, row_type=Row))
        driven = observe(model.keys())
    compare(jar, "PrunedPeer", MODULE, Row, model, driven, native, controls, traces,
            peer="CometBFT", control_batch=160, control_key=lambda log: log[0][:2])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Etna launcher revision")
    parser.add_argument("--traces", action="store_true", help="show independent histories")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"CometBFT v0.40.1 block sync with Etna dependencies at {revision}", flush=True)
    verify(args.jar.resolve(strict=True), revision, args.traces)


if __name__ == "__main__":
    main()
