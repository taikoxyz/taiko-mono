"""Compare missed-vote accounting with pinned EtnaStaking in both directions."""

import argparse
import json
import os
import re
from collections import namedtuple
from pathlib import Path

from check import REVISION, ROOT, protocol, run, tlc
from client import index
from restart import compare

Row = namedtuple("Row", "mode step bit deposit count held eff paid snapshot full total power")
SHORT = tuple(range(122, 131))
LONG = (122, 3720, 3721, 3722, 3839, 3840, 7320, 7321, 7322, 7423, 7424,
        10920, 10921, 10922, 11007, 11008)
SCHEDULES = {(mode, *SHORT) for mode in range(1, 8)} | {(8, *LONG)}
TESTS = {f"test_bond{mode}()": mode for mode in range(1, 9)}


def histories(traces):
    logs = index(traces, SCHEDULES)
    for trace in logs.values():
        if any(row.bit > 1 or row.held > 1 for row in trace):
            raise SystemExit(f"Non-binary bit or seat flag in mode {trace[0].mode}")
    return logs


def forge_rows(results, tests, label, row_type, *, paused=False):
    """Decode each named test's fixed-width ABI rows in execution order."""
    expected = label + "_PAUSED" if paused else label
    if results.keys() != tests.keys():
        raise SystemExit(f"Unexpected {label} tests {results.keys() ^ tests.keys()}")
    traces = []
    for name, mode in tests.items():
        test = results[name]
        if test["status"] != "Success":
            raise SystemExit(f"{label} mode {mode} did not pass")
        rows = []
        for line in test["decoded_logs"]:
            if not line.startswith(label):
                continue
            match = re.fullmatch(rf"{expected} 0x([0-9a-fA-F]{{{len(row_type._fields) * 64}}})", line)
            if not match:
                raise SystemExit(f"Expected {expected} observation in mode {mode}")
            data = match[1]
            row = row_type(*(int(data[i:i+64], 16) for i in range(0, len(data), 64)))
            if row.mode != mode:
                raise SystemExit(f"Unexpected mode {row.mode} in {name}")
            rows.append(row)
        traces.append(tuple(rows))
    return traces


def staking_histories(work, env, module, observe, *flags):
    """Run the same inputs twice, checking the proxy's pause state in every row."""
    command = ["forge", "test", "--offline", "-vv", "--json", *flags,
               "--match-contract", f"^{module}Test$"]

    def sample(paused):
        settings = {**env, "ETNA_STAKING_PAUSED": "true" if paused else "false"}
        output = run(command, work, env=settings, timeout=300)
        suite = json.loads(output)[f"alignment/{module}.t.sol:{module}Test"]
        return observe(suite["test_results"], paused)

    regular, paused = sample(False), sample(True)
    if regular != paused:
        raise SystemExit(f"{module} histories differ with staking paused")
    return regular


def observations(results, paused=False):
    return histories(forge_rows(results, TESTS, "BOND", Row, paused=paused))


def forge(work, model=None):
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment"}
    if model is None:
        env.pop("ETNA_BOND_STEPS", None)
    else:
        # Supply just the interval ends, miss bits and transactions. The
        # contract computes the charges, releases and stores on every block.
        env["ETNA_BOND_STEPS"] = ",".join(
            str(x) for key in sorted(model) for row in model[key]
            for x in (row.mode, row.step, row.bit, row.deposit))
    # Forge accounts for all 10,887 block starts in a single test transaction.
    return staking_histories(work, env, "BondTrace", observations, "--block-gas-limit", "250000000")


def controls_at(trace, i):
    bad = [trace[:i] + trace[i+1:], trace[:i+1] + trace[i:]]
    for field, x in trace[i]._asdict().items():
        bad.append(trace[:i] + (trace[i]._replace(**{field: x ^ 1}),) + trace[i+1:])
    return bad


def controls(logs):
    bad = []
    for trace in logs.values():
        height = 10921 if trace[0].mode == 8 else 128
        i = next(j for j, row in enumerate(trace) if row.step == height)
        bad.extend(controls_at(trace, i))
    return bad


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Git revision of EtnaStaking")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna missed-vote accounting at {revision}", flush=True)
    model = histories(tlc(jar, "Bond", module="BondTrace", row_type=Row))
    with protocol(revision, "BondTrace.t.sol") as work:
        driven = forge(work, model)
        native = forge(work)
    compare(jar, "Bond", "BondTrace", Row, model, driven, native, controls, args.traces, peer="Forge")


if __name__ == "__main__":
    main()
