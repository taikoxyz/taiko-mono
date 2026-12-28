"""Compare governance delivery and withdrawal at the original exit deadline."""

import argparse
import json
import os
from collections import namedtuple
from pathlib import Path

from bond import forge_rows
from check import REVISION, ROOT, protocol, run, tlc
from restart import compare

MODULE = "WithdrawalTrace"
DRIVEN = {1, 4, 6, 7}
NATIVE = {2, 3, 5, 8}
Row = namedtuple("Row", "mode step slot action outcome bridge1 bridge2 last flag1 flag0 "
                        "owner0 eff0 eff1 sink received exit0")


def index(histories, expected):
    logs = {}
    for rows in histories:
        if not rows:
            raise SystemExit("Empty withdrawal history")
        mode = rows[0].mode
        if mode in logs or mode not in expected:
            raise SystemExit(f"Unexpected withdrawal mode {mode}")
        route = (mode - 1) % 4 + 1
        # All routes include an early withdrawal attempt. Messages are
        # delivered once each. Only a message sent out of order is retried.
        withdraw = 6 if mode in (5, 6) else 5
        calls = [1, 3, 2, withdraw] if route == 1 else [1, 2, 3, 4, withdraw]
        if route == 3:
            calls[-2:] = [withdraw, 4]
        before = 2 if route == 1 else 3
        inputs = [(mode, step, 0 if step <= before else 1 + int(route == 4), action)
                  for step, action in enumerate(calls, 1)]
        if [r[:4] for r in rows] != inputs:
            raise SystemExit(f"Missing or reordered message or withdrawal in mode {mode}")
        logs[mode] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing withdrawal schedules {expected - logs.keys()}")
    return logs


def environment(model):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if model is None:
        env.pop("ETNA_WITHDRAW_STEPS", None)
    else:
        env["ETNA_WITHDRAW_STEPS"] = ",".join(
            str(value) for mode in sorted(model) for row in model[mode] for value in row[:4])
    return env


def observe(work, model=None):
    modes = NATIVE if model is None else DRIVEN
    tests = {f"test_withdrawal{i}()": mode for i, mode in enumerate(sorted(modes), 1)}
    output = run(["forge", "test", "--offline", "-vv", "--json", "--match-contract",
                  "^WithdrawalTraceTest$"], work, env=environment(model), timeout=300)
    suite = json.loads(output)["alignment/WithdrawalTrace.t.sol:WithdrawalTraceTest"]
    return index(forge_rows(suite["test_results"], tests, "WITHDRAW", Row), modes)


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field, value in zip(Row._fields, row):
                yield rows[:i] + (row._replace(**{field: value+1}),) + rows[i+1:]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna L2 governance delivery and withdrawal at {pin}", flush=True)
    model = index(tlc(jar, "Forfeit", module=MODULE, row_type=Row), DRIVEN)
    with protocol(pin, MODULE + ".t.sol") as work:
        native = observe(work)
        driven = observe(work, model)
    compare(jar, "Forfeit", MODULE, Row, model, driven, native, controls,
            args.traces, peer="Bridge, controller and staking", control_batch=110)


if __name__ == "__main__":
    main()
