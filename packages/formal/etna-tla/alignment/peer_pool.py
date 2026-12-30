"""Import the winning landing into the pinned geth blob pool and repeat both submissions."""

import argparse
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import resubmit
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import images, run_case
from publication import parse
from restart import compare, typed
from wait import index as by_input

MODULE = "PeerPoolTrace"
SCENARIO = resubmit.SCENARIO
GETH = "github.com/taikoxyz/taiko-geth@v1.18.1-0.20261009020728-8a71a2ecb3b7"
GRID = {(p, r, d) for p in (0, 2) for r in (2, 3, 4) for d in (1, 3)}
NATIVE = {(p, r, d) for p, r, d in GRID if (p // 2 + r + d // 2) % 2}
DRIVEN = GRID - NATIVE
CAPTURES = {(p, 0, r) for p, r, _ in GRID}
Row = namedtuple("Row", "prefix route depth event blocks held receipt nonce pending_nonce paid tip rejected")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:3])
    for key, rows in logs.items():
        if [r.event for r in rows] != [1, 2, 3, 4]:
            raise SystemExit(f"Incomplete peer pool history for {key}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[4:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        yield changed(rows, 3, rejected=1)
        yield changed(rows, 0, held=3-rows[0].held)
        yield rows[:1] + tuple(r._replace(receipt=3-r.receipt) for r in rows[1:])


def match_capture(captures, logs):
    for (p, r, d), rows in logs.items():
        source = {x.event: x for x in captures[p, 0, r]}
        selected, mined = source[10], source[6]
        if ((rows[0].held, rows[0].tip) != (selected.peer_pool, selected.included)
                or any((x.receipt, x.nonce, x.paid, x.tip) !=
                       (mined.receipt, mined.nonce, mined.paid, mined.included) for x in rows[1:])):
            raise SystemExit(f"Import disagrees with landing capture for {(p, r, d)}")


def build(directory, pin):
    directory.mkdir()
    env = {**os.environ, "GOWORK": "off", "GOTOOLCHAIN": "local", "GOFLAGS": "", "GOPROXY": "off"}
    manifests = {name: run(["git", "show", f"{pin}:{name}"], ROOT) for name in ("go.mod", "go.sum")}
    for name, text in manifests.items():
        (directory / name).write_text(text)
    shutil.copyfile(HERE / "testdata/peer_pool_test.go", directory / "peer_pool_test.go")
    identity = run(["go", "list", "-mod=readonly", "-m", "-f",
                   "{{with .Replace}}{{.Path}} {{.Version}} {{.Sum}}{{end}}",
                   "github.com/ethereum/go-ethereum"], directory, env=env).strip()
    if (not identity.startswith(GETH.replace("@", " ") + " h1:")
            or identity not in manifests["go.sum"].splitlines()):
        raise SystemExit(f"Expected {GETH} and its pinned checksum, found {identity!r}")
    print("Peer pool", identity, flush=True)
    run(["go", "test", "-c", "-mod=readonly", "-buildvcs=false", "-o", "peer.test", "."],
        directory, env=env, timeout=600)
    if any((directory / name).read_text() != text for name, text in manifests.items()):
        raise SystemExit("Go manifests changed while building the importing pool")


def observe(directory, fixtures, model=None, *, traces=False):
    native = model is None
    env = {k: v for k, v in os.environ.items() if not k.startswith("ETNA_")}
    env["ETNA_POOL_FIXTURES"] = str(fixtures.resolve())
    if not native:
        if model.keys() != GRID:
            raise SystemExit("Missing peer pool inputs")
        env["ETNA_IMPORT_INPUTS"] = json.dumps(sorted(DRIVEN.intersection(model)))
    output = run(["./peer.test", "-test.run", "^TestPeerPool$", "-test.v", "-test.timeout", "2m"],
                 directory, env=env)
    records = [line for line in output.splitlines() if line.startswith("ETNA ")]
    if traces:
        for line in records:
            print("peer::native" if native else "peer::driven", line, flush=True)
    try:
        histories = [typed(json.loads(line[5:]), Row) for line in records]
    except (TypeError, ValueError) as error:
        raise SystemExit(f"Malformed peer observation: {error}") from error
    return index(histories, NATIVE if native else DRIVEN)


def capture(jar, client, executable, pins, *, traces=False):
    lander = (client / "crates/lander").resolve()
    output = run_case(client, executable, pins, "resubmit::capture", "ETNA_IMPORT_INPUTS",
                      package="crates/lander")
    if traces:
        for line in output.splitlines():
            if line.startswith("ETNA "):
                print("resubmit::capture", line, flush=True)
    histories = resubmit.index(parse(output, lander, resubmit.Row), CAPTURES)
    reference = resubmit.index(tlc(jar, SCENARIO, module=resubmit.MODULE, row_type=resubmit.Row))
    if histories != {k: reference[k] for k in CAPTURES}:
        raise SystemExit("Landing capture disagrees with ResubmitTrace")
    return histories, lander / "pool-fixtures"


def sources():
    files = ("peer_pool.py", "testdata/peer_pool_test.go", MODULE + ".cfg", MODULE + ".tla")
    return {**resubmit.sources(), **{HERE / name: (HERE / name).read_bytes() for name in files}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna landing and peer pool at {pin}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        directory = Path(temp) / "geth"
        build(directory, pin)
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = resubmit.build(client, pin)
        captures, fixtures = capture(jar, client, executable, pins, traces=args.traces)
        native = observe(directory, fixtures, traces=args.traces)
        driven = observe(directory, fixtures, model, traces=args.traces)
        match_capture(captures, {**native, **driven})
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="geth peer pool", control_batch=78,
            control_key=lambda t: t[0][:3])
    if sources() != start:
        raise SystemExit("Peer pool comparison inputs changed during the run")


if __name__ == "__main__":
    main()
