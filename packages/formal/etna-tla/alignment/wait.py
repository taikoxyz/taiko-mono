"""Compare ProcessProposal and FinalizeBlock waits with the pinned ABCI app."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import compare, typed

Row = namedtuple("Row", "mode event route subject result disk selected anchor")
# Route 1 delivers X. Routes 2 and 3 deliver Y with or without a local judgment of Y.
INPUTS = {
    "ProposalWait": {(mode, route) for mode in range(1, 6) for route in (1, 2, 3)
                     if mode <= 3 or route != 1},
    "FinalizeHandover": {(6, 1)},
    "ConsensusLifecycle": {(7, 1)},
}


def index(histories, expected, *, inputs=lambda row: (row.mode, row.route)):
    result = {}
    for trace in histories:
        keys = {inputs(row) for row in trace}
        if len(keys) != 1:
            raise SystemExit(f"Missing or inconsistent wait inputs in {trace}")
        key, = keys
        if key in result:
            raise SystemExit(f"Duplicate wait schedule {key}")
        result[key] = trace
    if result.keys() != expected:
        raise SystemExit(f"Missing wait inputs {expected - result.keys()}, "
                         f"extra {result.keys() - expected}")
    return result


def controls(logs):
    bad = []
    for (_, route), trace in logs.items():
        # Alter one observation at a time, even when the commit still agrees.
        for i, row in enumerate(trace):
            bad.append(trace[:i] + trace[i + 1:])
            if row.event in (1, 3):
                bad.extend([changed(trace, i, result=1), changed(trace, i, disk=42)])
            elif row.event == 2:
                bad.append(changed(trace, i, result=3 - row.result))
            elif row.event == 4:
                bad.extend([changed(trace, i, selected=3 - row.selected),
                            changed(trace, i, anchor=100 if row.anchor == 101 else 101),
                            changed(trace, i, disk=41)])
            # Also rule out a spurious wait on an immediate response.
            if row.event in (2, 4) and (i == 0 or trace[i - 1].event != row.event - 1):
                pending = trace[0]._replace(event=row.event - 1, subject=row.subject, result=0)
                bad.append(trace[:i] + (pending,) + trace[i:])
        if route == 3:
            # A cold Y has no local ProcessProposal response, even if X was accepted.
            extra = trace[-1]._replace(event=2, disk=41, selected=0, anchor=100)
            bad.append(trace[:-1] + (extra, trace[-1]))
    return bad


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local git revision of the client")
    parser.add_argument("--traces", action="store_true", help="print independent client observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna ABCI waits at {revision}", flush=True)
    models = {name: index(tlc(jar, name, module="WaitTrace", row_type=Row), keys)
              for name, keys in INPUTS.items()}
    schedules = set().union(*models.values())
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)

        def observe(inputs):
            rows = replay(client, "wait::replay", inputs)
            return index([typed(trace, Row) for trace in rows], schedules)

        native = observe(None)
        driven = observe(schedules)
        for name, model in models.items():
            compare(jar, name, "WaitTrace", Row, model,
                    {k: driven[k] for k in model}, {k: native[k] for k in model},
                    controls, args.traces, peer="ABCI")


if __name__ == "__main__":
    main()
