"""Check FilePV retries across one restart against a local KMS test server."""

import argparse
import json
import os
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import ROOT, changed, run, tlc
from persistence import launcher_tree, stage_fixtures
from restart import compare, typed
from wait import index as by_input

# The default Etna comparison revision predates the service backend.
SIGNER_REVISION = "75399e2f88626cb248be8578d398bf4ff55af07c"
SCENARIO = "SignerRestart"
MODULE = "KeyRetryTrace"
Row = namedtuple("Row", "site refusals cut event saved calls reply")
DRIVEN = {(0, 0, 0), (1, 1, 0), (1, 1, 1), (2, 1, 0), (2, 1, 1), (2, 2, 1), (3, 1, 0)}
NATIVE = {(0, 0, 0)} | {(site, n, cut) for site in (1, 2, 3) for n in (1, 2)
                       for cut in range(1 if site == 3 else n + 1)}


def index(histories, expected=DRIVEN):
    logs = by_input(histories, expected, inputs=lambda row: row[:3])
    for (site, n, cut), rows in logs.items():
        if cut:
            events = (1,) + (2,) * cut + (4, 5) + (2,) * (n - cut) + (3,)
        elif site == 3:
            events = (1, 3, 4) + (2,) * n + (5,)
        else:
            events = (1,) + (2,) * n + (3, 4, 5)
        if tuple(row.event for row in rows) != events:
            raise SystemExit(f"Incomplete or reordered signing history for {(site, n, cut)}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            yield changed(rows, i, saved=3 - row.saved)
            yield changed(rows, i, calls=row.calls + 1)
            yield changed(rows, i, reply=1 - row.reply)
        if rows[-1].event == 5:
            # A saved block signature might appear to avoid the service
            # entirely. Drop even the refusals on the repeated extension.
            reopened = next(i for i, row in enumerate(rows) if row.event == 4)
            yield rows[:reopened + 1] + (rows[-1]._replace(calls=rows[reopened].calls),)


def verify(jar, revision, traces):
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off", "RUN_ETNA_COMET": ""}
    with TemporaryDirectory() as temp:
        work = Path(temp)
        launcher_tree(work, revision)
        if not (work / "kms_test.go").is_file():
            raise SystemExit(f"Launcher at {revision} has no local KMS fixture")
        stage_fixtures(work, ("key_retry_test.go",))
        run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false", "-o", "retry.test", "."],
            work, env=env, timeout=300)

        def observe(inputs=None):
            cases = "" if inputs is None else json.dumps(sorted(inputs))
            output = run(["./retry.test", "-test.v", "-test.run=^TestEtnaKeyRetry$",
                          "-test.timeout=120s"], work, timeout=135,
                         env={**env, "ETNA_KEY_RETRY": cases})
            histories = [typed(json.loads(line[5:]), Row) for line in output.splitlines()
                         if line.startswith("ETNA ")]
            return index(histories, NATIVE if inputs is None else inputs)

        independent = observe()
        model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
        driven = observe(model.keys())
    compare(jar, SCENARIO, MODULE, Row, model, driven, independent, controls, traces,
            peer="FilePV + local KMS", control_batch=120, control_key=lambda rows: rows[0][:3])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=SIGNER_REVISION, help="local launcher revision with KMS")
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna signing service at {revision}", flush=True)
    verify(args.jar.resolve(strict=True), revision, args.traces)


if __name__ == "__main__":
    main()
