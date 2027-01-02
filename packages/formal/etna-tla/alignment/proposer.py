"""Compare the first vote after a restored proposer diverges from a replay."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import REVISION, ROOT, changed, run, tlc
from restart import compare, stock_consensus, typed


MODULE = "ProposerTrace"
SCENARIO = "ProposerRestore"
SOURCES = {1, 2}
Row = namedtuple("Row", "source event height agrees rejected signed block nil")


def index(histories, expected=SOURCES):
    paths = {}
    for rows in histories:
        sources = {row.source for row in rows}
        if len(sources) != 1 or any(row.height != 142 for row in rows):
            raise SystemExit(f"Missing or inconsistent proposer inputs {rows}")
        source, = sources
        if source not in expected or source in paths:
            raise SystemExit(f"Unexpected or duplicate proposer source {source}")
        if tuple(row.event for row in rows) not in ((1, 3), (1, 2, 3)):
            raise SystemExit(f"Incomplete proposer history {rows}")
        paths[source] = rows
    if paths.keys() != expected:
        raise SystemExit(f"Missing proposer sources {expected - paths.keys()}")
    return paths


def observe(launcher, model=None):
    def probe(*sources):
        data = stock_consensus(launcher, "--proposer-only", *map(str, sources))
        return index((typed(rows, Row) for rows in data["histories"]), set(sources) or SOURCES)

    if model is None:
        return probe()
    # A separate request per source detects a runner ignoring its input.
    return {key: probe(key)[key] for key in sorted(model)}


def controls(paths):
    for rows in paths.values():
        yield tuple(row._replace(source=3 - row.source) for row in rows)
        yield tuple(row._replace(agrees=1 - row.agrees) for row in rows)
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            yield changed(rows, i, height=row.height - 1)
            for field in ("agrees", "rejected", "signed", "block", "nil"):
                yield changed(rows, i, **{field: 1 - getattr(row, field)})
            if row.event == 2:
                yield changed(rows, i, signed=1, nil=1)
            if row.event == 3:
                yield changed(rows, i, signed=0, block=0, nil=0)
                yield changed(rows, i, block=row.nil, nil=row.block)


def verify(jar, revision, traces):
    with TemporaryDirectory() as temp:
        launcher = Path(temp)
        for name in ("go.mod", "go.sum"):
            target = f"{revision}:packages/taiko-client-rs/tools/etna-comet/{name}"
            (launcher / name).write_text(run(["git", "show", target], ROOT))
        stock_consensus(launcher, "--pin-only")
        native = observe(launcher)
        model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
        driven = observe(launcher, model)
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="CometBFT proposer")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Etna launcher revision")
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"CometBFT proposer with Etna dependencies at {revision}", flush=True)
    verify(args.jar.resolve(strict=True), revision, args.traces)


if __name__ == "__main__":
    main()
