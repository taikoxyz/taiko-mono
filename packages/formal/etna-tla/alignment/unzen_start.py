"""Follow the last Unzen block through Etna launch and its first confirmed vote."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from client import replay, stage
from restart import build_launcher, compare, stock_consensus, typed

MODULE = "UnzenStartTrace"
SCENARIO = "StateSync"
Row = namedtuple("Row", "lag advance event el stale head anchor pin slots ready gate "
                        "initial comet signed sign_step confirmed")
DRIVEN = {(0, 0), (1, 1)}
NATIVE = {(0, 1), (1, 0)}


def index(histories, expected):
    result = {}
    for trace in histories:
        if not trace:
            raise SystemExit("Empty switch history")
        key = trace[0][:2]
        if key not in expected or key in result or any(row[:2] != key for row in trace):
            raise SystemExit(f"Unexpected, repeated or mixed switch input {key}")
        if [r.event for r in trace] != list(range(2 - key[0], 11)):
            raise SystemExit(f"Incomplete switch history for {key}")
        result[key] = tuple(trace)
    if result.keys() != expected:
        raise SystemExit(f"Missing switch inputs {expected - result.keys()}")
    return result


def controls(logs):
    for rows in logs.values():
        yield tuple(row._replace(lag=row.lag ^ 1) for row in rows)
        yield tuple(row._replace(advance=row.advance ^ 1) for row in rows)
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            for field in Row._fields[2:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
            if row.event == 3:
                yield changed(rows, i, gate=2)
            if row.event == 7:
                yield changed(rows, i, confirmed=121)


def observe(client, model=None):
    data = replay(client, "unzen_start::run", None if model is None else set(model), ignored=True)
    return index((typed(trace, Row) for trace in data), NATIVE if model is None else DRIVEN)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local client git revision")
    parser.add_argument("--traces", action="store_true", help="print independent observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna switch at {revision}", flush=True)
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row), DRIVEN)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        stock_consensus(client / "tools/etna-comet", "--pin-only")
        build_launcher(client, extra=("rotation_test.go", "generation_test.go", "unzen_start_test.go"))
        native = observe(client)
        driven = observe(client, model)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls,
            args.traces, peer="Unzen switch ABCI/Comet", control_batch=90)


if __name__ == "__main__":
    main()
