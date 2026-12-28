"""Compare the same Comet home under two actual client builds and a changing L1 schedule."""

import argparse
import hashlib
import json
import os
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, decode, images, run_case
from restart import compare

PREVIOUS = "b91809d780f555db9583b92214318115aff7b745"
MODULE = "RolloutTrace"
Raw = namedtuple("Raw", "kind cancel late event client written anchored anchor target "
                        "before observed head cause ready kept fatal")
Row = namedtuple("Row", "kind cancel late event client written anchored fresh advance "
                        "cause ready kept fatal")
# Kind 1 schedules ruleset 1, kind 2 a planned stop. The new build can
# take over before the first attempt at the boundary or after it (late).
DRIVEN = {(1, 0, 0), (1, 1, 1), (2, 0, 1), (2, 1, 0)}
NATIVE = {(1, 0, 1): "unknown", (1, 1, 0): "rules_cancelled",
          (2, 0, 0): "stop", (2, 1, 1): "stop_cancelled"}


def project(rows):
    if len(rows) < 2:
        raise SystemExit("Missing client prefix or new L1 target")
    old, new = rows[0].anchor, rows[1].target
    if old >= new or rows[0].target != old:
        raise SystemExit("No new finalized L1 header")
    out = []
    for i, r in enumerate(rows):
        if (not r.before <= r.observed <= r.head
                or (i == 1 and r.head != r.before)
                or (r.cause and r.observed != r.head)
                or (i and r.before != rows[i - 1].head)
                or (i and r.target != new) or r.anchor not in (old, new)
                or (i and r.anchor < rows[i - 1].anchor)):
            raise SystemExit(f"Discontinuous client state {rows}")
        out.append(Row(*r[:7], int(r.anchor == new), min(2, r.observed - r.before), *r[12:]))
    return tuple(out)


def index(traces, expected):
    result = {}
    for rows in traces:
        if not rows:
            raise SystemExit("Empty client rollout")
        key = rows[0][:3]
        if (key not in expected or key in result or len(rows) != 3 + key[2]
                or any(r[:3] != key or r.event != i for i, r in enumerate(rows, 1))):
            raise SystemExit(f"Unexpected rollout {rows}")
        result[key] = rows
    if result.keys() != set(expected):
        raise SystemExit(f"Missing rollout inputs {set(expected) - result.keys()}")
    return result


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i + 1:]
            for field in Row._fields[4:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
            if row.cause:
                yield changed(rows, i, cause=0)


def select_binary(path):
    # The pinned test helper hardcodes Cargo's binary. Keep the command, CLI
    # arguments, Comet launcher and data directories unchanged across starts.
    source = path.read_text()
    spawn = 'std::process::Command::new(env!("CARGO_BIN_EXE_taiko-client"))'
    if source.count(spawn) != 1:
        raise SystemExit("Unexpected test process launcher")
    path.write_text(source.replace(spawn, "std::process::Command::new(crate::selected_client())"))


def compatible(revision):
    # Only operational upgrades preserving the deployment core are in scope.
    paths = ["packages/protocol/docs/etna/SPEC.md", "packages/protocol/contracts",
             "packages/taiko-client-rs/crates/abci/src", "packages/taiko-client-rs/tools/etna-comet",
             "packages/taiko-client-rs/crates/etna-core/src"]
    delta = run(["git", "diff", "--name-only", "--no-renames", "--no-ext-diff",
                 PREVIOUS, revision, "--", *paths], ROOT)
    if delta or revision == PREVIOUS:
        raise SystemExit(f"Expected distinct builds with matching protocol and app sources\n{delta}")


def build_old(client):
    cache = Path(os.environ.get("CARGO_TARGET_DIR", client / "target")).resolve()
    output = run(["cargo", "build", "--offline", "--locked", "--profile", "test", "-p",
                  "taiko-client", "--bin", "taiko-client", "--message-format=json-render-diagnostics"],
                 client, env={**os.environ, "CARGO_TARGET_DIR": str((cache / "etna-previous").resolve())},
                 timeout=2700)
    artifact, = [e for e in map(json.loads, output.splitlines())
                 if e.get("executable") and e["target"]["name"] == "taiko-client"]
    if Path(artifact["target"]["src_path"]).resolve() != client / "bin/client/src/main.rs":
        raise SystemExit("Previous build has the wrong source")
    dest = client / "previous-client"
    shutil.copy2(artifact["executable"], dest)
    with dest.open("rb") as program:
        digest = hashlib.sha256()
        for chunk in iter(lambda: program.read(1024 * 1024), b""):
            digest.update(chunk)
        print("Previous client SHA256", digest.hexdigest())
    return dest


def build(client, previous):
    build_comet(client)
    tests = client / "bin/client/tests"
    select_binary(tests / "support/process.rs")
    shutil.copyfile(HERE / "rollout.rs", tests / "formal_rollout.rs")
    shutil.copyfile(HERE / "validator_store.rs", tests / "support/validator_store.rs")
    shutil.copyfile(HERE / "commit.rs", tests / "support/formal_commit.rs")
    # Put all test-only files under support so Cargo does not discover
    # additional integration tests.
    shutil.copyfile(HERE / "signer_progress.rs", tests / "support/signer_progress.rs")
    previous.rename(tests / "support/previous-client")
    return build_test(client, "taiko-client", "formal_rollout")


def observe(client, exe, pins, model=None, traces=False):
    runs = []
    cases = NATIVE if model is None else model
    for key in sorted(cases):
        test = NATIVE[key] if model is None else "from_model"
        inputs = None if model is None else model[key][0][:3]
        output = run_case(client, exe, pins, test, "ETNA_ROLLOUT", inputs, package="bin/client")
        rows = decode(output, Raw)
        if rows[0][:3] != key:
            raise SystemExit(f"Wrong client rollout for {test}")
        if traces:
            print(test, "raw", *Raw._fields)
            for row in rows:
                print(" ", *row)
        runs.append(project(rows))
    return index(runs, cases)


def sources():
    names = ("rollout.py", "rollout.rs", "signer_progress.rs", "commit.rs", "validator_store.rs",
             "check.py", "client.py", "devnet.py", "restart.py", "RolloutTrace.tla", "RolloutTrace.cfg",
             "UpgradeSchedule.tla")
    return {name: (HERE / name).read_bytes() for name in names}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    jar = args.jar.resolve(strict=True)
    compatible(revision)
    print(f"Etna in-place restart from {PREVIOUS} to {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, "Upgrade", module=MODULE, row_type=Row), DRIVEN)
    with TemporaryDirectory() as temp:
        root = Path(temp).resolve()
        client = stage(root / "current", revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        previous = build_old(stage(root / "previous", PREVIOUS))
        exe = build(client, previous)
        driven = observe(client, exe, pins, model, args.traces)
        native = observe(client, exe, pins, traces=args.traces)
    if start != sources():
        raise SystemExit("Client rollout inputs changed during the run")
    compare(jar, "Upgrade", MODULE, Row, model, driven, native, controls, args.traces,
            peer="two client builds")


if __name__ == "__main__":
    main()
