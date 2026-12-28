"""Replay a disappearing block supplier and recovery in the stock block pool."""

import argparse
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from restart import compare, stock_consensus, typed

MODULE = "PeerGapTrace"
SCENARIO = "PeerGap"
# The lost request is for H. The supplier leaves either before its reply
# (cut=0) or just after (cut=1). A lagging or a new peer provides H.
EXPORT = {(3, 0, 1), (3, 1, 2), (4, 0, 2), (4, 1, 1)}
NATIVE = {(h, cut, route) for h in (3, 4) for cut in (0, 1) for route in (1, 2)}
Row = namedtuple("Row", "gap cut route event height source eligible limit caught first second "
                        "popped verified disk applied")


def index(histories, expected=EXPORT):
    logs = {}
    for rows in histories:
        keys = {row[:3] for row in rows}
        if len(keys) != 1:
            raise SystemExit(f"Empty or inconsistent peer gap history {rows}")
        key, = keys
        if key in logs or key not in expected:
            raise SystemExit(f"Unexpected or duplicate peer gap {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing peer gaps {expected - logs.keys()}")
    return logs


def controls(logs):
    bad = []
    for rows in logs.values():
        for i, row in enumerate(rows):
            bad.append(rows[:i] + rows[i + 1:])
            bad.append(changed(rows, i, caught=1 - row.caught))
            if row.event in (1, 2):
                bad.append(changed(rows, i, source=1 if row.source != 1 else 4))
                bad.append(changed(rows, i, height=row.height + 1))
            if row.event in (3, 4):
                bad.append(changed(rows, i, first=row.gap))
                bad.append(changed(rows, i, eligible=2))
                bad.append(changed(rows, i, limit=row.gap))
            if row.event in (2, 3, 4) and not row.second:
                for field in ("verified", "disk", "applied"):
                    bad.append(changed(rows, i, **{field: row.gap}))
            if row.event == 5:
                bad.append(changed(rows, i, verified=row.height - 1))
                bad.append(changed(rows, i, second=0))
                bad.append(changed(rows, i, disk=row.height))
            if row.event == 6:
                bad.append(changed(rows, i, popped=row.height - 1))
                bad.append(changed(rows, i, applied=row.height))
            if row.event in (6, 7, 8):
                bad.append(changed(rows, i, disk=row.height - 1))
    return bad


def verify(jar, revision, traces):
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off"}
    with TemporaryDirectory() as temp:
        work = Path(temp)
        for name in ("go.mod", "go.sum"):
            source = f"{revision}:packages/taiko-client-rs/tools/etna-comet/{name}"
            (work / name).write_text(run(["git", "show", source], ROOT))
        stock_consensus(work, "--pin-only")
        for name in ("pruned_peer_test.go", "peer_gap_test.go"):
            shutil.copy(HERE / "testdata" / name, work)
        run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false", "-o", "gap.test", "."],
            work, env=env, timeout=300)

        def observe(inputs=None):
            schedule = "" if inputs is None else json.dumps(sorted(inputs))
            output = run(["./gap.test", "-test.v", "-test.run=^TestPeerGap$", "-test.timeout=75s"],
                         work, env={**env, "ETNA_PEER_GAP": schedule}, timeout=90)
            rows = (typed(json.loads(line[5:]), Row) for line in output.splitlines()
                    if line.startswith("ETNA "))
            return index(rows, NATIVE if inputs is None else EXPORT)

        native = observe()
        model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
        driven = observe(model)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="CometBFT", control_batch=120, control_key=lambda log: log[0][:3])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"CometBFT peer gap with Etna dependencies at {revision}", flush=True)
    verify(args.jar.resolve(strict=True), revision, args.traces)


if __name__ == "__main__":
    main()
