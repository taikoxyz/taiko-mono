"""Replay a rolled-back EtnaStaking payout through the client's signing decisions."""

import argparse
import json
import os
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from bond import controls_at, forge_rows
from check import REVISION, ROOT, changed, protocol, run, tlc
from client import index, replay, stage
from restart import compare, typed
from snapshot import observations

MODES = range(41, 45)
HEIGHTS = range(225, 261)
SCHEDULES = {(mode, *HEIGHTS) for mode in MODES}
TESTS = {f"test_retry{mode}()": mode for mode in MODES}
Bond = namedtuple("Bond", "mode step missed failed bit count eff held snapshot full total paid")
Sets = namedtuple("Sets", "mode step success snapshot full total signing following queued updates")
Row = namedtuple("Row", (*Bond._fields, *Sets._fields[-4:]))


def actions(model):
    return ",".join(str(x) for key in sorted(model) for row in model[key]
                    for x in (row.mode, row.step, row.missed, row.failed))


def merge(bonds, decisions):
    if len(bonds) != len(decisions):
        raise SystemExit("Expected one signing decision per staking call")
    rows = []
    for b, d in zip(bonds, decisions):
        if (b.mode, b.step, 1-b.failed, b.snapshot, b.full, b.total) != d[:6]:
            raise SystemExit(f"Snapshot mismatch {b} vs {d}")
        rows.append(Row(*b, *d[-4:]))
    return tuple(rows)


def observe(work, client, model=None):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if model is None:
        env.pop("ETNA_RETRY_STEPS", None)
    else:
        env["ETNA_RETRY_STEPS"] = actions(model)
    output = run(["forge", "test", "--offline", "-vv", "--json", "--match-contract",
                  "^RetryTraceTest$"], work, env=env, timeout=300)
    results = json.loads(output)["alignment/RetryTrace.t.sol:RetryTraceTest"]["test_results"]
    bonds = index(forge_rows(results, TESTS, "RETRY", Bond), SCHEDULES)
    # Hand Rust the raw snapshot words from this run. It computes the
    # H+2 set without the model's expected members or validator updates.
    cases = observations(results, MODES, HEIGHTS, "retry")
    (client / "crates/abci/snapshots.json").write_text(json.dumps(cases))
    actual = replay(client, "snapshot::retry", None, ignored=True)
    decisions = index((typed(history, Sets) for history in actual), SCHEDULES)
    return {key: merge(bonds[key], decisions[key]) for key in sorted(bonds)}


def controls(logs):
    bad = []
    at = HEIGHTS.index(256)
    for rows in logs.values():
        bad.extend(controls_at(rows, at))
        retry = next(i for i in range(at+1, len(rows)) if not rows[i].failed)
        bad.extend([changed(rows, at, held=0, count=0, eff=1458, paid=542),
                    changed(rows, at, snapshot=256, full=256, total=6000),
                    changed(rows, at+1, signing=0),
                    changed(rows, at+2, signing=2000),
                    changed(rows, retry, full=128),
                    changed(rows, retry, paid=380 if rows[retry].paid == 542 else 542),
                    changed(rows, retry+2, signing=2000)])
    return bad


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Git revision of both packages")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna payout rollback and committee retry at {revision}", flush=True)
    model = index(tlc(jar, "MissRetry", module="PenaltyTrace", row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp, protocol(revision, "RetryTrace.t.sol") as work:
        client = stage(Path(temp), revision)
        driven = observe(work, client, model)
        native = observe(work, client)
    compare(jar, "MissRetry", "PenaltyTrace", Row, model, driven, native, controls,
            args.traces, peer="Forge/client")


if __name__ == "__main__":
    main()
