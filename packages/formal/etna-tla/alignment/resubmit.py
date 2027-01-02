"""Track one landing through transaction manager retries without a second runner step."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import reference
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import images, run_case
from publication import parse
from restart import compare
from wait import index as by_input

MODULE = "ResubmitTrace"
SCENARIO = "Backpressure"
# The same proof can span a competing prefix and several refused estimates.
# Route 0 keeps the original and 1 evicts it. In the split cases we mine
# the original (2), the retry (3), or the retry relayed to the original pool (4).
GRID = {(h, n, route) for h in (0, 2) for n in (0, 1, 2) for route in range(5)}
NATIVE = {(h, n, route) for h, n, route in GRID if (h // 2 + n + route) % 2}
DRIVEN = GRID - NATIVE
Row = namedtuple("Row", "prefix rounds route event estimates covered sends pool nonce receipt paid "
                        "included pending finalized records final_records snapshot outcome "
                        "peer_pool peer_pending polled")


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:3])
    for key, rows in logs.items():
        _, rounds, route = key
        retry = {0: [], 1: [4, 5]}.get(route, [4, 5, 10])
        if [r.event for r in rows] != [1, 2] + [3] * rounds + retry + [6, 7, 8, 9]:
            raise SystemExit(f"Incomplete resubmission history for {key}")
    return logs


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[4:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
            if row.event == 10:
                # The single-bit edits above already remove the original poll.
                yield changed(rows, i, polled=row.polled ^ 2)
        if rows[-1].route:
            # Both hashes can lead to the same tip. Keep the pool choice intact
            # and change only the four observations from mining onwards.
            for fields in (dict(receipt=3-rows[-1].receipt), dict(nonce=2, paid=2)):
                yield rows[:-4] + tuple(r._replace(**fields) for r in rows[-4:])


def stage_peer(client):
    # Extend only the disposable test harness. Reuse its startup code and
    # cleanup registry so an extra process needs no extra Docker subnet.
    source = client / "crates/test-harness/src/anvil.rs"
    text = source.read_text()
    start = "    pub async fn start() -> Result<Self> {"
    network = '        let mut docker = DockerEnv::create(format!("{suffix}-net")).await?;'
    end = "        Ok(Self { http, provider, docker, stopped: false })"
    if ("start_peer(" in text or any(text.count(s) != 1 for s in (start, network, end))
            or not text.index(start) < text.index(network) < text.index(end)):
        raise SystemExit("Unrecognized standalone Anvil startup")
    body = text.split(start)[1].split(end)[0].replace(network, "        let docker = &mut self.docker;")
    with source.open("a") as out:
        out.write("""
impl StandaloneAnvil {
    pub async fn start_peer(&mut self) -> Result<RootProvider> {""" + body + """        Ok(provider)
    }
}
""")


def build(client, pin, *, snapshots=False):
    stage_peer(client)
    modules = ("snapshot_reorg",) if snapshots else ()
    checks = ("snapshot_reorg::checks_view",
              "snapshot_reorg::final_reorg::checks_generation_zero") if snapshots else ()
    return reference.build(client, pin, extra=("three_evidence", "pools", "resubmit", *modules),
                           support=("fork_rpc.rs", "final_reorg.rs", "recovery_reorg.rs", "recovery_work.rs") if snapshots else (),
                           checks=("three_evidence::checks_record_identity",
                                   "three_evidence::checks_verifier_trace",
                                   "three_evidence::checks_checkpoint_pins",
                                   "three_evidence::checks_signal_record", "resubmit::checks_replacement",
                                   "pools::checks_receipt_window", "pools::captures_second_send",
                                   *checks))


def observe(client, executable, pins, model=None, *, traces=False):
    native = model is None
    if not native and model.keys() != GRID:
        raise SystemExit("Missing resubmission inputs")
    case = "resubmit::native" if native else "resubmit::driven"
    inputs = None if native else sorted(DRIVEN.intersection(model))
    output = run_case(client, executable, pins, case, "ETNA_RESUBMIT_INPUTS", inputs,
                      package="crates/lander")
    if traces:
        for line in output.splitlines():
            if line.startswith("ETNA "):
                print(case, line, flush=True)
    return index(parse(output, (client / "crates/lander").resolve(), Row),
                 NATIVE if native else DRIVEN)


def sources():
    files = ("resubmit.py", "resubmit.rs", "pools.rs", "three_evidence.rs",
             MODULE + ".cfg", MODULE + ".tla")
    return {**reference.sources(), **{HERE / name: (HERE / name).read_bytes() for name in files}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna transaction manager at {pin}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client, pin)
        native = observe(client, executable, pins, traces=args.traces)
        driven = observe(client, executable, pins, model, traces=args.traces)
    compare(jar, SCENARIO, MODULE, Row, {k: model[k] for k in DRIVEN}, driven,
            native, controls, False, peer="Anvil resubmission", control_batch=96,
            control_key=lambda t: t[0][:3])
    if sources() != start:
        raise SystemExit("Resubmission comparison inputs changed during the run")


if __name__ == "__main__":
    main()
