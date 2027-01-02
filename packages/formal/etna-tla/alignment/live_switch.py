"""Run a nonzero switch and the first Etna landing with one local validator."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from restart import compare

MODULE = "LiveSwitchTrace"
SCENARIO = "Backpressure"
Row = namedtuple("Row", "start stale early event included finalized initial el old "
                        "head anchor trusted el_final confirmed parent comet renewed")
DRIVEN = {(1, 0, 1), (1, 1, 0), (2, 0, 0), (2, 1, 1)}
NATIVE = {(1, 0, 0): "plain_late", (1, 1, 1): "stale_early",
          (2, 0, 1): "longer_early", (2, 1, 0): "longer_stale_late"}


def index(histories, expected):
    logs = {}
    for rows in histories:
        if not rows:
            raise SystemExit("Empty switch history")
        key = rows[0][:3]
        if key not in expected or key in logs or any(row[:3] != key for row in rows):
            raise SystemExit(f"Unexpected, mixed or repeated switch inputs {key}")
        events = [1, 2, 3, 4, 5, 6] + [7] * key[2] + [8]
        if [row.event for row in rows] != events:
            raise SystemExit(f"Missing or reordered switch observation for {key}")
        logs[key] = tuple(rows)
    if logs.keys() != set(expected):
        raise SystemExit(f"Missing switch schedules {set(expected) - logs.keys()}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field, value in zip(Row._fields, row):
                yield changed(rows, i, **{field: value ^ 1})


def configure(client):
    """Pass the local Inbox fixture's scheduled timestamp to the test EL."""
    def change(file, *edits):
        path = client / "crates" / file
        data = path.read_text()
        for old, new in edits:
            if data.count(old) != 1:
                raise SystemExit(f"Unknown switch fixture in {file}: {old!r}")
            data = data.replace(old, new)
        path.write_text(data)

    # Each run has a separate process and a single EL. Reuse the stock
    # JSON allocation, predeploys and Engine API endpoint.
    with (client / "crates/test-harness/src/lib.rs").open("a") as out:
        out.write("\npub use rpc as formal_rpc;\n"
                  "pub static FORMAL_FORK: std::sync::OnceLock<u64> = std::sync::OnceLock::new();\n")
    change("test-harness/src/boot.rs",
           ('args.extend(RETH_CMD.split_whitespace());',
            'let fork = crate::FORMAL_FORK.get().context("missing EL fork")?.to_string();\n'
            '    let cmd = RETH_CMD.replace("--devnet-etna-timestamp 0", '
            '&format!("--devnet-etna-timestamp {fork}"));\n'
            '    ensure!(cmd != RETH_CMD, "unknown EL timestamp option");\n'
            '    args.extend(cmd.split_whitespace());'))
    change("lander/Cargo.toml",
           ('alloy-rpc-types = { workspace = true }',
            'alloy-rpc-types = { workspace = true, features = ["engine"] }'))
    change("lander/tests/support/contracts.rs",
           ('Self::deploy_network(1, 120, Some(fork_after))',
            'Self::deploy_network(1, 2, Some(fork_after))'),
           ('Address::repeat_byte(0x5e)', 'alloy_primitives::address!("0167001000000000000000000000000000000005")'),
           ('Address::repeat_byte(0x5f)', 'alloy_primitives::address!("0167001000000000000000000000000000010003")'),
           ('let l2 = StandaloneReth::start().await?;',
            'test_harness::FORMAL_FORK.set(switch.as_ref().context("switch")?.fork_timestamp).unwrap();\n'
            '        let l2 = StandaloneReth::start().await?;'))


def build(client):
    configure(client)
    tests = client / "crates/lander/tests"
    (tests / "formal").mkdir()
    for fixture in ("join_landing.rs", "live_switch.rs", "unzen_el.rs"):
        shutil.copyfile(HERE / fixture, tests / "formal" / fixture)
    # Reuse the archive's checkpoint forwarding helper and imports.
    target = tests / "formal_switch.rs"
    shutil.copyfile(tests / "switch.rs", target)
    with target.open("a") as out:
        out.write('\nuse support as contracts_support;\n#[path = "formal/join_landing.rs"]\n'
                  'mod join_landing;\n#[path = "formal/live_switch.rs"]\nmod live_switch;\n')
    build_comet(client)
    executable = build_test(client, "lander", "formal_switch")
    test = "join_landing::rejects_wrong_historical_evidence"
    if "1 passed" not in run([executable, "--exact", test], client):
        raise SystemExit(f"Missing switch check {test}")
    return executable


def observe(client, executable, pins, model=None):
    logs = {}
    for key in (NATIVE if model is None else sorted(model)):
        case = NATIVE[key] if model is None else "driven"
        schedule = None if model is None else key
        output = run_case(client, executable, pins, f"live_switch::{case}",
                          "ETNA_SWITCH_INPUTS", schedule, package="crates/lander")
        histories = parse(output, (client / "crates/lander").resolve(), Row)
        logs.update(index(histories, {key}))
    return logs


def sources():
    files = ["live_switch.py", "live_switch.rs", "join_landing.rs", "unzen_el.rs",
             "publication.py", "client.py", "devnet.py", "check.py", "restart.py",
             "PressureSteps.tla", MODULE + ".tla", MODULE + ".cfg"]
    inputs = [HERE / name for name in files] + list(HERE.parent.glob("*.tla"))
    return {path: path.read_bytes() for path in inputs}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna nonzero switch and first landing at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row), DRIVEN)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client)
        native = observe(client, executable, pins)
        driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Switch inputs changed during comparison")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, args.traces,
            peer="Unzen EL and first Etna landing", control_batch=128)


if __name__ == "__main__":
    main()
