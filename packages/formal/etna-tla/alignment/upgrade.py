"""Replay Inbox schedule writes and the ABCI decisions on their slot 260 words."""

import argparse
import json
import os
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from bond import forge_rows
from check import REVISION, ROOT, changed, protocol, run, tlc
from client import index, replay, stage
from restart import compare, typed

NOW = 1_760_000_780
MODES = range(1, 11)
TESTS = {f"test_upgrade{mode}()": mode for mode in MODES}
Call = namedtuple("Call", "mode step now kind rule time status active following rules_time stop raw")
Block = namedtuple("Block", "mode step height parent timestamp selected prepared processed finalized "
                            "head anchor fatal")
Row = namedtuple("Row", (*Call._fields[:-1], *Block._fields[2:]))


def base(case):
    return case if case <= 10 else case - 10


def steps(case):
    # Expect both the successful prefix and the first refused request, if any.
    last = (7, 9, 8, 9, 9, 9, 8, 8, 8, 7)[base(case) - 1]
    reopen = (90,) if case > 10 else ()
    return (*range(1, 9), *reopen, *range(9, last + 3))


SCHEDULES = {(case, *steps(case)) for case in range(1, 21)}


def call_row(case, call):
    return Row(case, *call[1:-1], *([0] * 10))


def join(case, calls, blocks):
    rows = tuple(call_row(case, c) for c in calls)
    rows += tuple(Row(*b[:2], *([0] * 9), *b[2:]) for b in blocks)
    if (any(c.mode != base(case) for c in calls) or any(r.mode != case for r in rows)
            or tuple(r.step for r in rows) != steps(case)):
        raise SystemExit(f"Incorrect schedule or block sequence in case {case}")
    return rows


def actions(model):
    # Both restart choices have the same two L1 inputs. Never send the
    # status, stored slot, selected rules, refusal or terminal height.
    commands = {}
    for (case, *_), rows in sorted(model.items()):
        mode = base(case)
        pair = tuple((mode, *r[1:6]) for r in rows[:2])
        if commands.setdefault(mode, pair) != pair:
            raise SystemExit(f"Reopen changed the L1 inputs of mode {mode}")
    return ",".join(str(x) for pair in commands.values() for call in pair for x in call)


def absolute(offset):
    if offset == 0:
        return 0
    if offset == 10000:
        return (1 << 48) - 1
    return NOW + offset


def schedules(calls):
    # Reconcile the four reported fields with the exact bytes, including
    # the reserved high bits. The ABCI fixture receives only the final word.
    result = []
    for (mode, *_), pair in sorted(calls.items()):
        for c in pair:
            fields = (c.active, c.following, absolute(c.rules_time), absolute(c.stop))
            if (any(x >= 1 << 48 for x in fields)
                    or sum(x << (48 * i) for i, x in enumerate(fields)) != c.raw):
                raise SystemExit(f"Inconsistent slot 260 for mode {mode}, step {c.step}")
        result.append((mode, f"0x{pair[-1].raw:064x}"))
    return result


def observe(work, client, model=None):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if model is None:
        env.pop("ETNA_UPGRADE_STEPS", None)
    else:
        env["ETNA_UPGRADE_STEPS"] = actions(model)
    output = run(["forge", "test", "--offline", "-vv", "--json", "--match-contract",
                  "^UpgradeTraceTest$"], work, env=env, timeout=300)
    results = json.loads(output)["alignment/UpgradeTrace.t.sol:UpgradeTraceTest"]["test_results"]
    calls = index(forge_rows(results, TESTS, "UPGRADE", Call), {(m, 1, 2) for m in MODES})
    (client / "crates/abci/schedules.json").write_text(json.dumps(schedules(calls)))
    actual = replay(client, "upgrade::schedule", None, ignored=True)
    expected = {(case, *steps(case)[2:]) for case in range(1, 21)}
    blocks = index((typed(rows, Block) for rows in actual), expected)
    histories = (join(case, calls[base(case), 1, 2], rows)
                 for (case, *_), rows in sorted(blocks.items()))
    return index(histories, SCHEDULES)


def controls(logs):
    for (case, *_), rows in logs.items():
        yield changed(rows, 0, status=0)
        yield changed(rows, 1, status=0)
        yield changed(rows, 1, rules_time=rows[1].rules_time ^ 1)
        yield changed(rows, 1, stop=rows[1].stop ^ 1)
        yield changed(rows, 2, timestamp=rows[2].timestamp + 1)
        yield changed(rows, 7, anchor=64)
        yield changed(rows, 7, head=5)
        yield changed(rows, selected=rows[-1].selected ^ 1)
        for name in ("prepared", "processed", "finalized"):
            yield changed(rows, **{name: 2 if getattr(rows[-1], name) == 1 else 1})
        yield changed(rows, fatal=1 - rows[-1].fatal)
        yield changed(rows, head=rows[-1].head ^ 1)
        if case > 10:
            yield rows[:8] + rows[9:]
            yield changed(rows, 8, anchor=64)
        if rows[-1].finalized == 3:
            yield changed(rows, -2, prepared=3, processed=3, finalized=3)
        if rows[-1].finalized == 2:
            yield changed(rows, finalized=3, fatal=1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Git revision of both packages")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna upgrade schedule at {revision}", flush=True)
    model = index(tlc(jar, "Upgrade", module="UpgradeTrace", row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp, protocol(revision, "UpgradeTrace.t.sol") as work:
        client = stage(Path(temp), revision)
        native = observe(work, client)
        driven = observe(work, client, model)
    compare(jar, "Upgrade", "UpgradeTrace", Row, model, driven, native, controls,
            args.traces, peer="Forge/ABCI", control_batch=64)


if __name__ == "__main__":
    main()
