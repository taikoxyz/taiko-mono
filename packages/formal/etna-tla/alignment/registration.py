"""Compare bond identity across a local checkpoint restore with pinned EtnaStaking."""

import argparse
import json
import os
from collections import namedtuple
from pathlib import Path

from bond import forge_rows
from check import REVISION, ROOT, protocol, run, tlc
from restart import compare

MODULE = "RegistrationTrace"
SCENARIO = "Registration"
DRIVEN = {1, 4}
NATIVE = {2, 3}
Row = namedtuple("Row", "mode step keep deadline bps height generation count target fresh "
                        "seat flag exit principal sink escrow")


def index(histories, expected):
    logs = {}
    for rows in histories:
        if not rows or rows[0].mode not in expected or rows[0].mode in logs:
            raise SystemExit("Missing or unexpected registration mode")
        mode = rows[0].mode
        keep = mode % 2
        bps = 1000 if mode <= 2 else 10000
        if [r[:5] for r in rows] != [(mode, i, keep, 1760100000 - 1 + keep, bps)
                                    for i in range(1, 7)]:
            raise SystemExit(f"Invalid registration schedule for mode {mode}")
        logs[mode] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing registration schedules {expected - logs.keys()}")
    return logs


def environment(model):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if model is None:
        env.pop("ETNA_REGISTRATIONS", None)
    else:
        # Only the branch, original authorization expiry and deployment rate.
        env["ETNA_REGISTRATIONS"] = ",".join(
            str(value) for mode in sorted(model) for value in (mode, *model[mode][0][2:5]))
    return env


def observe(work, model=None):
    modes = NATIVE if model is None else DRIVEN
    tests = {f"test_registration{i}()": m for i, m in enumerate(sorted(modes), 1)}
    output = run(["forge", "test", "--offline", "-vv", "--json", "--match-contract",
                  "^RegistrationTraceTest$"], work, env=environment(model), timeout=300)
    suite = json.loads(output)["alignment/RegistrationTrace.t.sol:RegistrationTraceTest"]
    return index(forge_rows(suite["test_results"], tests, "REGISTRATION", Row), modes)


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field, value in row._asdict().items():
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
    print(f"Etna registration and local checkpoint restore at {pin}", flush=True)
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row), DRIVEN)
    with protocol(pin, MODULE + ".t.sol") as work:
        native = observe(work)
        driven = observe(work, model)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces, peer="Forge")


if __name__ == "__main__":
    main()
