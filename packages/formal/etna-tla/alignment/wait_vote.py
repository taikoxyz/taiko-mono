"""Compare vote and queue observations at the stock CometBFT ABCI boundary."""

import argparse
import json
import os
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import drain
import late
from check import REVISION, ROOT, changed, run, tlc
from client import stage
from restart import compare, stock_consensus, typed
from wait import index

Row = namedtuple("Row", "mode power event height round vote peer timer applied saved")
# Reuse the proposal and finalization stimuli from wait.py. Comet sees the
# timing and result of each ABCI call, not the EL's reason for waiting.
INPUTS = {
    "ProposalWait": {(3, 2), (3, 3), (4, 2)},
    "FinalizeHandover": {(6, 0)},
    "ConsensusLifecycle": {(7, 0)},
}


def by_power(histories, expected):
    return index(histories, expected, inputs=lambda row: (row.mode, row.power))


def histories(output, test, row_type):
    lines = output.splitlines()
    if sum(line.startswith(f"--- PASS: {test} (") for line in lines) != 1:
        raise SystemExit(f"Missing or repeated {test}")
    logs = []
    for line in lines:
        if not line.startswith("ETNA "):
            continue
        rows = json.loads(line.removeprefix("ETNA "))
        if not isinstance(rows, list) or any(
                not isinstance(row, list) or len(row) != len(row_type._fields) for row in rows):
            raise SystemExit(f"Malformed stock wait observation {line}")
        logs.append(typed(rows, row_type))
    return logs


def read_output(output, expected):
    return by_power(histories(output, "TestEtnaWait", Row), expected)


def controls(logs):
    bad = []
    for trace in logs.values():
        for i, row in enumerate(trace):
            if len(trace) > 1:
                bad.append(trace[:i] + trace[i + 1:])
            # A new round, a consumed input or a premature application would
            # be observable even if the next block eventually matched.
            bad.extend([
                changed(trace, i, round=1),
                changed(trace, i, height=43 if row.height == 42 else 42),
                changed(trace, i, applied=42 if row.applied == 41 else 41),
                changed(trace, i, vote=1 if row.vote != 1 else 2),
                changed(trace, i, peer=1 - row.peer),
                changed(trace, i, timer=1 - row.timer),
                changed(trace, i, saved=1 - row.saved),
            ])
            if row.event == 2:
                bad.append(changed(trace, i, vote=0))
    return bad


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of the launcher")
    parser.add_argument("--traces", action="store_true", help="print independent stock observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    models = {name: by_power(tlc(jar, name, module="WaitVoteTrace", row_type=Row), keys)
              for name, keys in INPUTS.items()}
    schedules = set().union(*models.values())
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        binary = Path(temp, "etna-wait.test")
        stock = stock_consensus(client / "tools/etna-comet", "--build-wait", str(binary))
        print(f"Etna launcher at {revision} uses {stock['module']}", flush=True)

        def observe(test, variable, inputs):
            env = os.environ.copy()
            if inputs is None:
                env.pop(variable, None)
            else:
                env[variable] = json.dumps(sorted(inputs))
            return run([str(binary), f"-test.run=^{test}$", "-test.v", "-test.timeout=45s"],
                       temp, env=env, timeout=60)

        native = read_output(observe("TestEtnaWait", "ETNA_WAIT_INPUT", None), schedules)
        driven = read_output(observe("TestEtnaWait", "ETNA_WAIT_INPUT", schedules), schedules)
        for name, model in models.items():
            compare(jar, name, "WaitVoteTrace", Row, model,
                    {k: driven[k] for k in model}, {k: native[k] for k in model},
                    controls, args.traces, peer="CometBFT")

        def replay(test, variable, row_type):
            return lambda inputs: histories(observe(test, variable, inputs), test, row_type)

        drain.verify(jar, replay("TestEtnaDrain", "ETNA_DRAIN_INPUT", drain.Row), args.traces)
        late.verify(jar, replay("TestEtnaLate", "ETNA_LATE_INPUT", late.Row), args.traces)


if __name__ == "__main__":
    main()
