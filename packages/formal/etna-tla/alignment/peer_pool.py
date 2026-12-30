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
HEAD_MODULE = "PeerHeadTrace"
SCENARIO = resubmit.SCENARIO
GETH = "github.com/taikoxyz/taiko-geth@v1.18.1-0.20261009020728-8a71a2ecb3b7"
GRID = {(p, r, d) for p in (0, 2) for r in (2, 3, 4) for d in (1, 3)}
NATIVE = {(p, r, d) for p, r, d in GRID if (p // 2 + r + d // 2) % 2}
DRIVEN = GRID - NATIVE
CAPTURES = {(p, 0, r) for p, r, _ in GRID}
Row = namedtuple("Row", "prefix route depth event blocks held receipt nonce pending_nonce paid tip rejected")
HeadRow = namedtuple("HeadRow", (*Row._fields, "stored", "stored_receipt", "stored_nonce", "stored_tip"))


def head_index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:3])
    for key, rows in logs.items():
        depth = key[2]
        if ([r.event for r in rows] != [1, *([5] * depth), 2, 3, 4]
                or [r.stored for r in rows if r.event == 5] != list(range(1, depth + 1))):
            raise SystemExit(f"Incomplete head selection history for {key}")
    return logs


def match_direct(direct, split):
    if direct.keys() != split.keys():
        raise SystemExit("Head selection and direct import have different schedules")
    for key, rows in split.items():
        visible = tuple(Row(*r[:len(Row._fields)]) for r in rows if r.event != 5)
        if direct[key] != visible:
            raise SystemExit(f"Head selection disagrees with direct import for {key}")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:3])
    for key, rows in logs.items():
        if [r.event for r in rows] != [1, 2, 3, 4]:
            raise SystemExit(f"Incomplete peer pool history for {key}")
    return logs


def altered(rows):
    for i, row in enumerate(rows):
        yield rows[:i] + rows[i+1:]
        for field in row._fields[4:]:
            yield changed(rows, i, **{field: getattr(row, field) ^ 1})


def head_controls(logs):
    for rows in logs.values():
        yield from altered(rows)
        for i, row in enumerate(rows):
            if row.event == 5:
                # Expose the executed block as canonical before the head update.
                early = rows[-3]._replace(event=5, blocks=row.stored, stored=row.stored)
                yield rows[:i] + (early,) + rows[i+1:]


def controls(logs):
    for rows in logs.values():
        yield from altered(rows)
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


def build(directory, pin, *, extra=()):
    directory.mkdir()
    env = {**os.environ, "GOWORK": "off", "GOTOOLCHAIN": "local", "GOFLAGS": "", "GOPROXY": "off"}
    manifests = {name: run(["git", "show", f"{pin}:{name}"], ROOT) for name in ("go.mod", "go.sum")}
    for name, text in manifests.items():
        (directory / name).write_text(text)
    for name in ("peer_pool_test.go", *extra):
        shutil.copyfile(HERE / "testdata" / name, directory / name)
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


def run_peer(directory, fixtures, test, variable, inputs):
    env = {k: v for k, v in os.environ.items() if not k.startswith("ETNA_")}
    env["ETNA_POOL_FIXTURES"] = str(fixtures.resolve())
    if inputs is not None:
        env[variable] = json.dumps(sorted(inputs))
    return run(["./peer.test", "-test.run", test, "-test.v", "-test.timeout", "2m"],
               directory, env=env)


def read(output, marker, row_type, validate, expected, *, traces, native):
    records = [line for line in output.splitlines() if line.startswith(marker)]
    if traces:
        for line in records:
            print("peer::native" if native else "peer::driven", line, flush=True)
    try:
        histories = [typed(json.loads(line[len(marker):]), row_type) for line in records]
    except (TypeError, ValueError) as error:
        raise SystemExit(f"Malformed peer observation: {error}") from error
    return validate(histories, expected)


def observe(directory, fixtures, model=None, *, traces=False):
    native = model is None
    if not native and model.keys() != GRID:
        raise SystemExit("Missing peer pool inputs")
    output = run_peer(directory, fixtures, "^TestPeerPool$", "ETNA_IMPORT_INPUTS",
                      None if native else DRIVEN.intersection(model))
    expected = NATIVE if native else DRIVEN
    direct = read(output, "ETNA ", Row, index, expected, traces=traces, native=native)
    split = read(output, "ETNA_HEAD ", HeadRow, head_index, expected, traces=traces, native=native)
    match_direct(direct, split)
    return direct, split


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
    files = ("peer_pool.py", "testdata/peer_pool_test.go", MODULE + ".cfg", MODULE + ".tla",
             HEAD_MODULE + ".cfg", HEAD_MODULE + ".tla")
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
    heads = head_index(tlc(jar, SCENARIO, module=HEAD_MODULE, row_type=HeadRow))
    match_direct(model, heads)
    with TemporaryDirectory() as temp:
        directory = Path(temp) / "geth"
        build(directory, pin)
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = resubmit.build(client, pin)
        captures, fixtures = capture(jar, client, executable, pins, traces=args.traces)
        native, native_heads = observe(directory, fixtures, traces=args.traces)
        driven, driven_heads = observe(directory, fixtures, model, traces=args.traces)
        match_capture(captures, {**native, **driven})
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="geth peer pool", control_batch=78,
            control_key=lambda t: t[0][:3])
    compare(jar, SCENARIO, HEAD_MODULE, HeadRow, {k: heads[k] for k in DRIVEN}, driven_heads,
            native_heads, head_controls, False, peer="geth head selection", control_batch=60,
            control_key=lambda t: t[0][:3])
    if sources() != start:
        raise SystemExit("Peer pool comparison inputs changed during the run")


if __name__ == "__main__":
    main()
