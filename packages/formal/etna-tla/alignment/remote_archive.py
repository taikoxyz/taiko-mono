"""Reconstruct on fresh Reth through the pinned HTTP blob reader and a local archive."""

import argparse
import json
import re
import shutil
from collections import namedtuple
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread

import overlap
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from restart import compare

Row = namedtuple("Row", "rival gap step part requests status p c h blocks at calls head "
                        "finalized balance accepted")
EXPORT = {(2, 2), (3, 3)}
NATIVE = {(2, 3), (3, 2)}


def actions(model):
    return sorted(model)


def index(traces, expected):
    logs = {}
    for rows in traces:
        if not rows:
            raise SystemExit("Empty archive history")
        key = rows[0][:2]
        rival, _ = key
        # After the miss, the longer schedule also observes a stale HTTP 200.
        # Include every decoded header, even in the overlap.
        if key not in expected or key in logs or len(rows) != rival + 7 + (rival == 3) or any(
                row[:3] != (*key, i) for i, row in enumerate(rows, 1)):
            raise SystemExit(f"Invalid archive history {rows}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing archive inputs {expected - logs.keys()}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            if row.status == 404:
                yield changed(rows, i, status=200)
                yield changed(rows, i, head=row.head + 1)
                yield changed(rows, i, calls=row.calls + 1)
            if row.at and row.at <= row.c:
                yield changed(rows, i, calls=row.calls + 1)
            for field in Row._fields[3:]:
                value = getattr(row, field)
                yield changed(rows, i, **{field: value - 1 if value else 1})
        yield changed(rows, balance=246)


@contextmanager
def archive_server(root):
    requests = []

    class Handler(BaseHTTPRequestHandler):
        timeout = 10

        def log_message(self, *args):
            pass

        def do_GET(self):
            match = re.fullmatch(r"/([23][23])/blobs/(0x[0-9a-f]{64})", self.path)
            body = None
            if match:
                try:
                    body = root.joinpath(*match.groups()).read_bytes()
                except FileNotFoundError:
                    pass
            status = 404 if body is None else 200
            served = None if body is None else json.loads(body)["versioned_hash"]
            requests.append((self.path, status, served))
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body or b"")))
            self.end_headers()
            if body is not None:
                self.wfile.write(body)

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        (root / "endpoint").write_text(f"http://127.0.0.1:{server.server_port}")
        thread = Thread(target=server.serve_forever)
        thread.start()
        try:
            yield requests
        finally:
            server.shutdown()
            thread.join()


def audit(root, requests, logs):
    # Bind the reader's outcomes to actual server requests, including the
    # missing hash, the retry and all successful publications in exact order.
    expected = []
    for (rival, gap), rows in logs.items():
        mode = str(10 * rival + gap)
        versions = json.loads((root / mode / "versions.json").read_text())
        if len(versions) != 3 or len(set(versions)) != 3:
            raise SystemExit("Expected three distinct mined blob hashes")
        for row in rows:
            if row.status:
                if not 1 <= row.part <= 3:
                    raise SystemExit(f"Unexpected publication {row.part}")
                version = versions[row.part - 1]
                served = None
                if row.status == 200:
                    served = version if row.accepted else versions[0]
                expected.append((f"/{mode}/blobs/{version}", row.status, served))
    if requests != expected:
        raise SystemExit(f"HTTP requests {requests}, expected {expected}")


def sources():
    files = ("RemoteArchiveTrace.tla", "RemoteArchiveTrace.cfg", "remote_archive.rs",
             "remote_archive.py")
    return {**overlap.sources(True), **{name: (HERE / name).read_bytes() for name in files}}


def stage_remote(client):
    # The pinned test harness already depends on rpc. Expose only its public
    # reader to the temporary integration test, keeping Cargo.lock unchanged.
    with (client / "crates/test-harness/src/lib.rs").open("a") as out:
        out.write("\npub use rpc::blob::{BlobDataError, BlobDataSource};\n")
    tests = client / "crates/lander/tests"
    (tests / "formal").mkdir()
    for name in ("included.rs", "collect.rs", "remote_archive.rs"):
        shutil.copyfile(HERE / name, tests / "formal" / name)
    target = tests / "formal_remote.rs"
    shutil.copyfile(HERE / "archive.rs", target)
    with target.open("a") as out:
        out.write('\n#[path = "formal/remote_archive.rs"]\nmod remote;\n')


def observe(client, executable, pins, model=None):
    workspace = (client / "crates/lander").resolve()
    root = workspace / "formal-archive"
    root.mkdir(exist_ok=True)
    test = "remote::native" if model is None else "remote::driven"
    args = None if model is None else actions(model)
    with archive_server(root) as requests:
        output = run_case(client, executable, pins, test, "ETNA_REMOTE_INPUTS", args,
                          package="crates/lander")
    logs = index(parse(output, workspace, Row), NATIVE if model is None else EXPORT)
    audit(root, requests, logs)
    return logs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna loopback archive reconstruction at {pin}", flush=True)
    start = sources()
    module = "RemoteArchiveTrace"
    model = index(tlc(jar, "Settlement", module=module, row_type=Row), EXPORT)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        stage_remote(client)
        build_comet(client)
        executable = build_test(client, "lander", "formal_remote")
        native = observe(client, executable, pins)
        driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Remote archive comparison inputs changed during the run")
    compare(jar, "Settlement", module, Row, model, driven, native, controls,
            args.traces, peer="HTTP archive")


if __name__ == "__main__":
    main()
